import Darwin
import Foundation
import os

/// AE#1095: parked segment cache retained on disk across stop/reload of the same source.
final class ParkedSegmentSession: @unchecked Sendable {

    struct Key: Equatable, Sendable {
        let url: URL
        let options: LoadOptions
        let output: HLSVideoEngine.ParkingOutputConfiguration

        func firstDifference(from other: Key) -> String? {
            if url != other.url { return "source URL" }
            if options != other.options { return "load options" }
            if output != other.output { return "session output configuration" }
            return nil
        }
    }

    struct UnindexedSource: Equatable, Sendable {
        let byteSize: Int64
        let durationSeconds: Double

        func describes(byteSize: Int64?, durationSeconds: Double) -> Bool {
            byteSize == self.byteSize && durationSeconds == self.durationSeconds
        }
    }

    let key: Key
    let plan: [HLSVideoEngine.Segment]
    let segments: SegmentCache.ParkedSegments
    let epochAxis: EpochAxisTable
    let playlistShiftSeconds: Double
    let subtitles: SubtitlePacketStore
    let unindexedSource: UnindexedSource?

    private struct ReleaseState {
        var markerFD: Int32
        var released = false
    }

    private let state: OSAllocatedUnfairLock<ReleaseState>

    init(key: Key, plan: [HLSVideoEngine.Segment], segments: SegmentCache.ParkedSegments,
         epochAxis: EpochAxisTable, playlistShiftSeconds: Double, subtitles: SubtitlePacketStore,
         unindexedSource: UnindexedSource? = nil, markerFD: Int32) {
        self.key = key
        self.plan = plan
        self.segments = segments
        self.epochAxis = epochAxis
        self.playlistShiftSeconds = playlistShiftSeconds
        self.subtitles = subtitles
        self.unindexedSource = unindexedSource
        self.state = OSAllocatedUnfairLock(uncheckedState: ReleaseState(markerFD: markerFD))
    }

    deinit { release(removingDirectory: true, reason: nil) }

    var directory: URL { segments.directory }
    var totalBytes: Int { segments.totalBytes }

    static func makeDirectory(besides sessionDir: URL) -> (url: URL, markerFD: Int32)? {
        let url = sessionDir.deletingLastPathComponent()
            .appendingPathComponent("parked-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            EngineLog.emitLazy("[SegmentCache] parked directory create failed at \(url.path): \(error)", category: .session)
            return nil
        }
        return (url, SessionDirectoryLiveness.acquire(sessionDir: url, logPrefix: "[SegmentCache]"))
    }

    func discard(reason: String) { release(removingDirectory: true, reason: reason) }

    func finishAdoption(segments: Int, bytes: Int, frontier: Int) {
        release(removingDirectory: true, reason: nil)
        EngineLog.emitLazy(
            "[SegmentCache] adopted \(segments) parked segment(s), \(bytes / (1 << 20)) MiB; "
            + "the producer starts at idx=\(frontier) (AE#1095)",
            category: .session)
    }

    private func release(removingDirectory: Bool, reason: String?) {
        let fd: Int32? = state.withLockUnchecked { s -> Int32? in
            guard !s.released else { return nil }
            s.released = true
            let held = s.markerFD
            s.markerFD = -1
            return held
        }
        guard let fd else { return }
        if fd >= 0 { Darwin.close(fd) }
        if removingDirectory { try? FileManager.default.removeItem(at: segments.directory) }
        if let reason {
            EngineLog.emitLazy(
                "[SegmentCache] discarded the parked session (\(segments.files.count) segment(s), "
                + "\(segments.totalBytes / (1 << 20)) MiB): \(reason) (AE#1095)",
                category: .session)
        }
    }
}

/// AE#1095: process-wide single slot for the parked segment session.
final class ParkedSegmentSessionStore: @unchecked Sendable {
    static let shared = ParkedSegmentSessionStore()

    private struct State {
        var parked: ParkedSegmentSession?
        var exitHookInstalled = false
        var looks: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var lookCount: UInt64 { state.withLockUnchecked { $0.looks } }

    func park(_ session: ParkedSegmentSession, ifNoLookSince stopLook: UInt64) {
        let result: (accepted: Bool, previous: ParkedSegmentSession?, installHook: Bool) =
            state.withLockUnchecked { s -> (Bool, ParkedSegmentSession?, Bool) in
                guard s.looks == stopLook else { return (false, nil, false) }
                let previous = s.parked
                s.parked = session
                let install = !s.exitHookInstalled
                s.exitHookInstalled = true
                return (true, previous, install)
            }
        guard result.accepted else {
            session.discard(reason: "a session started before the stop finished parking")
            return
        }
        if result.installHook {
            atexit { ParkedSegmentSessionStore.shared.discard(reason: "the process is exiting") }
        }
        result.previous?.discard(reason: "replaced by a newer stop")
        EngineLog.emitLazy(
            "[SegmentCache] parked \(session.segments.files.count) segment(s), "
            + "\(session.totalBytes / (1 << 20)) MiB, for the next load of the same source (AE#1095)",
            category: .session)
    }

    func take(matching key: ParkedSegmentSession.Key) -> ParkedSegmentSession? {
        let candidate: ParkedSegmentSession? = state.withLockUnchecked { s -> ParkedSegmentSession? in
            s.looks &+= 1
            let held = s.parked
            s.parked = nil
            return held
        }
        guard let candidate else { return nil }
        if let difference = candidate.key.firstDifference(from: key) {
            candidate.discard(reason: "the next load differs in its \(difference)")
            return nil
        }
        return candidate
    }

    func discard(unlessParkedFor url: URL?, reason: String) {
        let candidate: ParkedSegmentSession? = state.withLockUnchecked { s -> ParkedSegmentSession? in
            s.looks &+= 1
            guard let held = s.parked, held.key.url != url else { return nil }
            s.parked = nil
            return held
        }
        candidate?.discard(reason: reason)
    }

    func discard(reason: String) {
        let candidate: ParkedSegmentSession? = state.withLockUnchecked { s -> ParkedSegmentSession? in
            s.looks &+= 1
            let held = s.parked
            s.parked = nil
            return held
        }
        candidate?.discard(reason: reason)
    }

    var parkedBytes: Int { state.withLockUnchecked { $0.parked?.totalBytes ?? 0 } }
}

// MARK: - Prefetch Disk Budget (#207)

enum PrefetchDiskBudget {
    static let minAheadSegments = 10

    static func shouldPark(forwardBytes: Int,
                           budgetBytes: Int,
                           head: Int,
                           consumerTarget: Int,
                           minAheadSegments: Int = minAheadSegments) -> Bool {
        guard budgetBytes > 0, forwardBytes >= budgetBytes else { return false }
        return head - consumerTarget >= minAheadSegments
    }
}

// MARK: - Cross-Session Retention Claims (#687)

final class RetentionClaims: @unchecked Sendable {
    static let shared = RetentionClaims()

    final class Claim: @unchecked Sendable {
        let bytes: Int
        let heldBackBytes: Int
        private let id = UUID()
        private let ledger: RetentionClaims

        fileprivate init(bytes: Int, heldBackBytes: Int, ledger: RetentionClaims,
                         entries: inout [UUID: Entry]) {
            self.bytes = bytes
            self.heldBackBytes = heldBackBytes
            self.ledger = ledger
            entries[id] = Entry(bytes: bytes, used: nil)
        }

        func track(_ used: @escaping @Sendable () -> Int) {
            ledger.entriesLock.withLockUnchecked { $0[id]?.used = used }
        }

        func release() {
            _ = ledger.entriesLock.withLockUnchecked { $0.removeValue(forKey: id) }
        }

        deinit { release() }
    }

    fileprivate struct Entry {
        let bytes: Int
        var used: (@Sendable () -> Int)?
    }

    private let entriesLock = OSAllocatedUnfairLock(uncheckedState: [UUID: Entry]())

    func claim(volumeAvailableBytes: Int64?, sizing: (Int64?) -> Int) -> Claim {
        entriesLock.withLockUnchecked { entries -> Claim in
            let heldBack = entries.values.reduce(0) { $0 + max(0, $1.bytes - ($1.used?() ?? 0)) }
            let left = volumeAvailableBytes.map { max(0, $0 - Int64(heldBack)) }
            return Claim(bytes: max(0, sizing(left)), heldBackBytes: heldBack, ledger: self, entries: &entries)
        }
    }
}

// MARK: - Stale Session Sweep at Load (AE#1148)

extension SessionDirectoryLiveness {
    static func sweepCrashRemnants(
        segmentsBase: URL = SegmentCache.defaultBaseDirectory,
        packetSpoolParent: URL = SoftwarePacketDiskFIFO.defaultParentDirectory,
        now: Date = Date()
    ) -> (segments: SweepResult, packetSpool: SweepResult) {
        let segments = SegmentCache.sweepStaleSessionDirs(baseDir: segmentsBase, currentSession: nil, now: now)
        let packetSpool = SoftwarePacketDiskFIFO.sweepStaleSessionDirs(parentDirectory: packetSpoolParent, now: now)
        return (segments, packetSpool)
    }

    static let loadSweepInterval: TimeInterval = 600

    struct LoadSweepThrottle: Sendable {
        var lastScheduled: Date?

        mutating func admit(now: Date, interval: TimeInterval = loadSweepInterval) -> Bool {
            if let last = lastScheduled, now.timeIntervalSince(last) < interval, now >= last { return false }
            lastScheduled = now
            return true
        }
    }

    private static let loadSweepQueue = DispatchQueue(label: "aether.stale-session-sweep", qos: .utility)
    private static let loadSweepThrottle = OSAllocatedUnfairLock(initialState: LoadSweepThrottle())

    static func scheduleSweepAtLoad(now: Date = Date()) {
        guard loadSweepThrottle.withLock({ $0.admit(now: now) }) else { return }
        loadSweepQueue.async {
            let result = sweepCrashRemnants()
            let removed = result.segments.removedCount + result.packetSpool.removedCount
            let failures = result.segments.failureCount + result.packetSpool.failureCount
            guard removed > 0 || failures > 0 else { return }
            EngineLog.emitLazy("[AetherEngine] AE#1148: stale sweep at load removed=\(removed) failures=\(failures)",
                           category: .session)
        }
    }
}
