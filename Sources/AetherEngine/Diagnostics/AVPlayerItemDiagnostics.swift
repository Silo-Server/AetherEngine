import AVFoundation
import Foundation
import os

/// Off-main carrier for synchronous AVFoundation getters (#134, AE#597). Serial queues draw from
/// the overcommit root; dedicated threads bypass even ~512 blocked overcommit threads.
enum AVFoundationOffMain {
    private struct UncheckedRefs<Refs>: @unchecked Sendable { let refs: Refs }
    private final class OneShotResume<T: Sendable>: @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<CheckedContinuation<T?, Never>?>
        init(_ c: CheckedContinuation<T?, Never>) { state = OSAllocatedUnfairLock(initialState: c) }
        func resume(_ value: T?) {
            state.withLock { c -> CheckedContinuation<T?, Never>? in defer { c = nil }; return c }?.resume(returning: value)
        }
    }
    private static let deadlineQueue = DispatchQueue(label: "com.aetherengine.avfoundation.read.deadline")

    static func read<Refs, T: Sendable>(_ refs: Refs, on queue: DispatchQueue, _ body: @escaping @Sendable (Refs) -> T) async -> T {
        let boxed = UncheckedRefs(refs: refs)
        return await withCheckedContinuation { c in queue.async { c.resume(returning: body(boxed.refs)) } }
    }
    static func read<Refs, T: Sendable>(_ refs: Refs, _ body: @escaping @Sendable (Refs) -> T) async -> T {
        let boxed = UncheckedRefs(refs: refs)
        return await withCheckedContinuation { c in spawnWorker { c.resume(returning: body(boxed.refs)) } }
    }
    static func read<Refs, T: Sendable>(_ refs: Refs, timeout: TimeInterval, _ body: @escaping @Sendable (Refs) -> T) async -> T? {
        let boxed = UncheckedRefs(refs: refs)
        return await withCheckedContinuation { c in
            let gate = OneShotResume<T>(c), deadline = DispatchWorkItem { gate.resume(nil) }
            deadlineQueue.asyncAfter(deadline: .now() + timeout, execute: deadline)
            let boxedDeadline = UncheckedRefs(refs: deadline)
            spawnWorker { let value = body(boxed.refs); boxedDeadline.refs.cancel(); gate.resume(value) }
        }
    }
    private static func spawnWorker(_ work: @escaping @Sendable () -> Void) {
        let w = Thread { work() }; w.name = "com.aetherengine.avfoundation.read"; w.qualityOfService = .utility; w.start()
    }
}

struct ItemDiagnosticRequest: OptionSet, Sendable {
    let rawValue: Int
    static let access = Self(rawValue: 1 << 0), error = Self(rawValue: 1 << 1), failure = Self(rawValue: 1 << 2), counters = Self(rawValue: 1 << 3)
}

struct ItemLogCounters: Sendable {
    var transferredBytes: Int64?, droppedFrames: Int?
    mutating func merge(_ other: Self) {
        if let b = other.transferredBytes { transferredBytes = max(transferredBytes ?? 0, b) }
        if let f = other.droppedFrames { droppedFrames = max(droppedFrames ?? 0, f) }
    }
}

struct ItemDiagnosticSnapshot: Sendable {
    struct Access: Sendable { var uri: String?; var server: String?; var bytes: Int64; var requests: Int; var stalls: Int; var droppedFrames: Int }
    struct Error: Sendable { var code: Int; var domain: String; var comment: String?; var uri: String?; var server: String? }
    var access: [Access]?, errors: [Error]?, failureDetails: [String] = [], failedTracks: [AVPlayerItemTrack]?

    var counters: ItemLogCounters {
        guard let access else { return ItemLogCounters() }
        var bytes: Int64 = 0, hasB = false, dropped = 0, hasD = false
        for e in access {
            if e.bytes >= 0 { bytes += e.bytes; hasB = true }
            if e.droppedFrames >= 0 { dropped += e.droppedFrames; hasD = true }
        }
        return ItemLogCounters(transferredBytes: hasB ? bytes : nil, droppedFrames: hasD ? dropped : nil)
    }

    nonisolated static func read(_ item: AVPlayerItem, _ request: ItemDiagnosticRequest) -> Self {
        var s = Self()
        if !request.intersection([.error, .failure]).isEmpty {
            s.errors = item.errorLog()?.events.map { Error(code: $0.errorStatusCode, domain: $0.errorDomain, comment: $0.errorComment, uri: $0.uri, server: $0.serverAddress) }
        }
        if !request.intersection([.access, .failure, .counters]).isEmpty {
            s.access = item.accessLog()?.events.map {
                Access(uri: $0.uri, server: $0.serverAddress, bytes: $0.numberOfBytesTransferred,
                       requests: $0.numberOfMediaRequests, stalls: $0.numberOfStalls, droppedFrames: $0.numberOfDroppedVideoFrames)
            }
        }
        if request.contains(.failure) {
            s.failedTracks = item.tracks
            let dur = item.duration.seconds
            s.failureDetails = [
                "item.presentationSize=\(item.presentationSize)", "item.seekableTimeRanges.count=\(item.seekableTimeRanges.count)",
                "item.loadedTimeRanges.count=\(item.loadedTimeRanges.count)",
                "item.canPlayFastForward=\(item.canPlayFastForward) canPlayFastReverse=\(item.canPlayFastReverse) canStepForward=\(item.canStepForward)",
                "item.duration=\(dur.isFinite ? String(format: "%.2f", dur) : "indef")",
                "item.appliesPerFrameHDRDisplayMetadata=\(item.appliesPerFrameHDRDisplayMetadata)",
            ]
        }
        return s
    }
}

/// Process-wide two-lane admission pool for off-main item diagnostic reads (AE#597).
@MainActor
final class ItemDiagnosticReadPool {
    static let shared = ItemDiagnosticReadPool()
    nonisolated static let maximumConcurrentReads = 2
    nonisolated static let defaultReadTimeout: TimeInterval = 15
    private let readTimeout: TimeInterval
    private var pending: [AVPlayerItemDiagnostics] = []
    private(set) var runningCount = 0
    var pendingCount: Int { pending.count }
    init(readTimeout: TimeInterval = ItemDiagnosticReadPool.defaultReadTimeout) { self.readTimeout = readTimeout }

    fileprivate func schedule(_ reader: AVPlayerItemDiagnostics) {
        guard !reader.inFlight else { return }
        pending.removeAll { $0 === reader }
        if reader.retired { pending.append(reader) }
        else { pending.insert(reader, at: pending.firstIndex(where: \.retired) ?? pending.endIndex) }
        drain()
        for r in pending.filter(\.retired).dropLast(AVPlayerItemDiagnostics.maximumPendingRetirements) { r.finishRetirement(complete: false) }
    }
    fileprivate func remove(_ reader: AVPlayerItemDiagnostics) { pending.removeAll { $0 === reader } }

    private func drain() {
        while runningCount < Self.maximumConcurrentReads, !pending.isEmpty {
            let reader = pending.removeFirst()
            guard let req = reader.takeRequest() else { continue }
            runningCount += 1
            let item = reader.item, read = reader.read, timeout = readTimeout
            Task { @MainActor in
                let snap = await AVFoundationOffMain.read(item, timeout: timeout) { read($0, req) }
                runningCount -= 1
                if let snap { reader.complete(snap, request: req) } else { reader.abandon() }
                drain()
            }
        }
    }
}

/// Coalesced per-item diagnostic reader with retirement counter reconciliation.
@MainActor
final class AVPlayerItemDiagnostics {
    typealias Read = @Sendable (AVPlayerItem, ItemDiagnosticRequest) -> ItemDiagnosticSnapshot
    static let accessLogLimit = 5
    static let maximumPendingRetirements = 1
    private static var loggedAbandonedRead = false

    fileprivate let item: AVPlayerItem, read: Read
    private let pool: ItemDiagnosticReadPool
    private var pending: ItemDiagnosticRequest = [], active = true, seenErrors = 0, seenAccessEntries = 0
    fileprivate var retired = false
    private(set) var inFlight = false, counters = ItemLogCounters(), accessLogCount = 0
    var onSnapshot: ((ItemDiagnosticSnapshot, ItemDiagnosticRequest) -> Void)?
    private var onRetired: ((ItemLogCounters, Bool) -> Void)?

    init(item: AVPlayerItem, pool: ItemDiagnosticReadPool = .shared, read: @escaping Read = ItemDiagnosticSnapshot.read) {
        self.item = item; self.pool = pool; self.read = read
    }
    func request(_ reason: ItemDiagnosticRequest) { guard active, !retired else { return }; pending.formUnion(reason); pool.schedule(self) }
    func recordCounters(_ value: ItemLogCounters) { counters.merge(value) }
    func retire(_ completion: @escaping (ItemLogCounters, Bool) -> Void) {
        guard active else { return }; retired = true; onSnapshot = nil; onRetired = completion; pending = .counters; pool.schedule(self)
    }
    func cancel() { active = false; pending = []; onSnapshot = nil; onRetired = nil; pool.remove(self) }
    fileprivate func finishRetirement(complete: Bool) { let c = onRetired; cancel(); c?(counters, complete) }
    fileprivate func takeRequest() -> ItemDiagnosticRequest? {
        guard active, !inFlight, !pending.isEmpty else { return nil }; let r = pending; pending = []; inFlight = true; return r
    }
    fileprivate func abandon() {
        inFlight = false; guard active else { return }
        if !Self.loggedAbandonedRead {
            Self.loggedAbandonedRead = true
            EngineLog.emitLazy("[AetherEngine] #597 a diagnostic read was given up on: the media server did not answer within the lane's budget. Further ones are silent.", category: .engine)
        }
        if retired { finishRetirement(complete: false); return }
        if !pending.isEmpty { pool.schedule(self) }
    }
    fileprivate func complete(_ snapshot: ItemDiagnosticSnapshot, request: ItemDiagnosticRequest) {
        inFlight = false; guard active else { return }
        counters.merge(snapshot.counters)
        if retired { if request == .counters { finishRetirement(complete: true); return } } else { onSnapshot?(snapshot, request) }
        if !pending.isEmpty { pool.schedule(self) }
    }
    func newErrors(in snapshot: ItemDiagnosticSnapshot) -> [ItemDiagnosticSnapshot.Error] {
        guard let e = snapshot.errors else { return [] }; let out = Array(e.dropFirst(seenErrors)); seenErrors = e.count; return out
    }
    func newAccessEntries(in snapshot: ItemDiagnosticSnapshot) -> [ItemDiagnosticSnapshot.Access] {
        guard let e = snapshot.access else { return [] }
        let out = Array(e.dropFirst(seenAccessEntries).prefix(Self.accessLogLimit - accessLogCount))
        seenAccessEntries = e.count; accessLogCount += out.count; return out
    }
}
