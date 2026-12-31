import Darwin
import Foundation
import os

/// A cancelled producer must not be reported as a full volume.
enum SegmentWriteAdmission: Sendable, Equatable { case admitted, cancelled, storageExhausted, invalidRequest }

/// Sliding-window cache for HLS-fMP4 segments, in files (`aether-segments/<uuid>/seg-N-G.m4s`) or in memory under
/// the same names. All mutable state is guarded by `condition` (`NSCondition`).
final class SegmentCache: @unchecked Sendable {

    static let defaultBackwardWindow = 20, maxFoldRunLength = 64, sealedStagingMemory = 64
    typealias StaleSweepResult = SessionDirectoryLiveness.SweepResult

    /// AE#412: offset of a segment's first sync sample from its plan boundary (`<= 0` opens on sync).
    enum VideoReach: Equatable, Sendable {
        case syncAt(offsetSeconds: Double), none
        func serves(offsetSeconds: Double) -> Bool {
            guard case .syncAt(let syncOffset) = self else { return false }
            return syncOffset <= offsetSeconds
        }
    }

    struct ParkedSegments: Sendable {
        let directory: URL; let files: [Int: URL]; let bytes: [Int: Int]
        let reaches: [Int: VideoReach]; let foldCounts: [Int: Int]; let initSegment: Data
        var lineages: [Int: SegmentLineage] = [:]
        var totalBytes: Int { bytes.values.reduce(0, +) }
    }

    enum InProgressState: Equatable { case writing, sealed(bytes: Int), abandoned }
    struct KeepableRun: Equatable, Sendable { let frontier: Int; let breaker: Int? }

    private let condition = NSCondition()
    /// Set where the session keeps its segments in memory (SegmentCache+Memory.swift).
    let memory: SegmentMemoryStore?
    var memoryState = MemoryState()
    private let fileBytes = OSAllocatedUnfairLock(initialState: Int64(0))
    private var fullWaitSeconds: Double = 0, fullWaitSince: DispatchTime?
    private let availableVolumeBytes: @Sendable (URL) -> Int64?
    private let reusesVolumeCapacity: Bool
    private let onResidentSetChanged: (@Sendable () -> Void)?
    private let forwardWindow: Int, backwardWindow: Int, retentionBudgetBytes: Int
    let hardDiskLimitBytes: Int?, freeDiskReserveBytes: Int, sessionDir: URL

    private var stagingReservations: [URL: Int] = [:], hardDiskWaiters = 0, hardDiskRejectedWrites = 0
    private let nativeLiveDVRPolicy: LiveDVRRetentionPolicy?
    private var nativeLiveRetentionFloor = 0
    private lazy var nativeLiveExpiryQueue = DispatchQueue(label: "com.aetherengine.live-expiry", qos: .utility)
    private var nativeLiveExpiryTimer: DispatchSourceTimer?

    private(set) var entries: [Int: URL] = [:], entryBytes: [Int: Int] = [:], inProgress: [Int: URL] = [:]
    private var sealedFromStaging: [URL: Int] = [:], sealedStagingOrder: [URL] = []
    private var stagingProgress: UInt64 = 0, stagingProgressWaiters = 0, changeGeneration: UInt64 = 0

    private var initSegment: Data? {
        didSet { if initSegment != oldValue { initGeneration = Self.nextInitGeneration() } }
    }
    private var initGeneration: UInt64 = 0, adoptedParkedInit = false
    private static let initGenerationCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static func nextInitGeneration() -> UInt64 {
        initGenerationCounter.withLock { counter -> UInt64 in counter &+= 1; return counter }
    }
    private var initVersions: [(versionID: Int, fromSegment: Int, data: Data)] = []

    private var closed = false, _parkedSinceStore = false, _producerParked = false, storageExhaustedLatch = false
    private var storeObserver: (@Sendable (Int, Int, Bool) -> Void)?
    private var _evictionCount = 0, _totalBytes = 0, _highestStoredIndex = -1, _totalStoredCount = 0
    private var _lastFailure: SessionCacheFailureReason? = nil, _lastCleanupReason: SessionCacheCleanupReason? = nil
    private var _lastCleanupResult: SessionCacheCleanupResult = .notRun
    private(set) var currentTargetIndex = -1, fetchFloor = -1, fetchFront = -1, diskAdmissionMissTarget: Int? = nil
    private var lockFD: Int32 = -1, fileGeneration: UInt64 = 0
    private(set) var foldCounts: [Int: Int] = [:], lineages: [Int: SegmentLineage] = [:], videoReaches: [Int: VideoReach] = [:]

    private static let volumeCapacityReuseSeconds: Double = 0.5
    private let volumeProbe = OSAllocatedUnfairLock<(at: DispatchTime, free: Int64, admittedSince: Int64)?>(uncheckedState: nil)

    func withCondition<T>(_ body: () -> T) -> T {
        condition.lock(); defer { condition.unlock() }; return body()
    }
    func signalLocked() { changeGeneration &+= 1; condition.broadcast() }
    func changeGenerationMark() -> UInt64 { withCondition { changeGeneration } }

    init(forwardWindow: Int = 10, backwardWindow: Int = SegmentCache.defaultBackwardWindow,
         retentionBudgetBytes: Int = 0, hardDiskLimitBytes: Int? = nil, freeDiskReserveBytes: Int = 0,
         availableVolumeBytes: (@Sendable (URL) -> Int64?)? = nil, baseDirectory: URL? = nil,
         sessionID: String = UUID().uuidString, now: Date = Date(),
         nativeLiveDVRPolicy: LiveDVRRetentionPolicy? = nil, memoryLimits: SegmentMemoryLimits? = nil,
         onResidentSetChanged: (@Sendable () -> Void)? = nil) {
        self.memory = memoryLimits.map { SegmentMemoryStore(limits: $0) }
        self.forwardWindow = forwardWindow; self.backwardWindow = backwardWindow
        self.retentionBudgetBytes = retentionBudgetBytes
        self.hardDiskLimitBytes = hardDiskLimitBytes.map { max(1, $0) }
        self.freeDiskReserveBytes = max(0, freeDiskReserveBytes)
        self.availableVolumeBytes = availableVolumeBytes ?? SegmentCache.availableVolumeBytes
        self.reusesVolumeCapacity = availableVolumeBytes == nil
        self.nativeLiveDVRPolicy = nativeLiveDVRPolicy; self.onResidentSetChanged = onResidentSetChanged
        let baseDir = baseDirectory ?? Self.defaultBaseDirectory
        self.sessionDir = baseDir.appendingPathComponent(sessionID, isDirectory: true)
        do { try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: nil) } catch {
            _lastFailure = .sessionDirectoryCreationFailed
            EngineLog.emitLazy("[SegmentCache] session dir create failed at \(sessionDir.path): \(error)", category: .session)
            if Self.isOutOfSpace(error) { storageExhaustedLatch = true }
        }
        // Acquire liveness marker before sweeping sibling directories (AE#451).
        self.lockFD = SessionDirectoryLiveness.acquire(sessionDir: sessionDir, logPrefix: "[SegmentCache]")
        let sweep = Self.sweepStaleSessionDirs(baseDir: baseDir, currentSession: sessionID, now: now)
        if sweep.failureCount > 0 {
            _lastFailure = .staleSweepFailed
            EngineLog.emitLazy("[SegmentCache] bounded stale sweep: inspected=\(sweep.inspectedCount) removed=\(sweep.removedCount) failures=\(sweep.failureCount)", category: .session)
        }
    }

    deinit { nativeLiveExpiryTimer?.cancel(); memoryState.pressureSource?.cancel(); memoryState.checkTimer?.cancel(); releaseLiveMarker() }

    private func releaseLiveMarker() {
        let fd = withCondition { () -> Int32 in let cur = lockFD; lockFD = -1; return cur }
        if fd >= 0 { Darwin.close(fd) }
    }

    private func nextSegmentFileURL(index: Int) -> URL {
        let generation = withCondition { () -> UInt64 in fileGeneration += 1; return fileGeneration }
        return sessionDir.appendingPathComponent("seg-\(index)-\(generation).m4s")
    }

    static var defaultBaseDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("aether-segments", isDirectory: true)
    }

    static func sweepStaleSessionDirs(baseDir: URL, currentSession: String?, now: Date = Date(),
                                      maxEntries: Int = 128, maxRemovals: Int = 16) -> StaleSweepResult {
        SessionDirectoryLiveness.sweepStale(base: baseDir, currentSession: currentSession, now: now,
                                            maxEntries: maxEntries, maxRemovals: maxRemovals, logPrefix: "[SegmentCache]")
    }

    var storageExhausted: Bool { withCondition { storageExhaustedLatch } }

    func noteStorageExhausted() {
        let first = withCondition { () -> Bool in let f = !storageExhaustedLatch; storageExhaustedLatch = true; return f }
        if first { EngineLog.emitLazy("[SegmentCache] the segment volume is out of space at \(sessionDir.path)", category: .session) }
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isOutOfSpace(underlying) }
        return false
    }

    // MARK: - Writer side

    func setInit(_ data: Data) {
        condition.lock()
        if adoptedParkedInit {
            adoptedParkedInit = false
            if initSegment != data {
                EngineLog.emitLazy(
                    "[SegmentCache] the producer's init (\(data.count) B) differs from the parked "
                    + "session's (\(initSegment?.count ?? 0) B) (AE#1095)",
                    category: .session)
            }
        }
        initSegment = data
        signalLocked()
        condition.unlock()
    }

    func addInitVersion(_ data: Data, fromSegment: Int) {
        condition.lock()
        defer { condition.unlock() }
        if let i = initVersions.firstIndex(where: { $0.fromSegment == fromSegment }) {
            initVersions[i].data = data
        } else {
            let nextID = (initVersions.map { $0.versionID }.max() ?? 0) + 1
            initVersions.append((versionID: nextID, fromSegment: fromSegment, data: data))
            initVersions.sort { $0.fromSegment < $1.fromSegment }
        }
        signalLocked()
    }

    func initVersionID(forSegment index: Int) -> Int {
        condition.lock(); defer { condition.unlock() }
        var id = 0
        for v in initVersions where v.fromSegment <= index { id = v.versionID }
        return id
    }

    /// Snapshot of SSAI init boundaries (sorted ascending by `fromSegment`) for lock-free playlist scans.
    func initVersionTable() -> [(versionID: Int, fromSegment: Int)] {
        condition.lock(); defer { condition.unlock() }
        guard !initVersions.isEmpty else { return [] }
        return initVersions.map { (versionID: $0.versionID, fromSegment: $0.fromSegment) }
    }

    /// Single-lock cache metadata needed by `VideoSegmentProvider.mediaPlaylistSnapshot(generation:)`.
    func playlistSnapshotInputs(needsResidentFloor: Bool) -> (
        initVersions: [(versionID: Int, fromSegment: Int)],
        meanEntryBytes: Int?,
        targetIndex: Int,
        residentFloor: Int?
    ) {
        condition.lock(); defer { condition.unlock() }
        let versions = initVersions.isEmpty ? [] : initVersions.map { (versionID: $0.versionID, fromSegment: $0.fromSegment) }
        let mean = (!entries.isEmpty && _totalBytes > 0) ? (_totalBytes / entries.count) : nil
        let floor: Int?
        if needsResidentFloor, let top = entries.keys.max() {
            var k = top
            while entries[k] != nil { k -= 1 }
            floor = k + 1
        } else {
            floor = nil
        }
        return (versions, mean, currentTargetIndex, floor)
    }

    func initData(versionID: Int) -> Data? {
        condition.lock(); defer { condition.unlock() }
        if versionID == 0 { return initSegment }
        return initVersions.first(where: { $0.versionID == versionID })?.data
    }

    private func restoreSessionDirIfMissing() -> Bool {
        condition.lock()
        let isClosed = closed
        condition.unlock()
        guard !isClosed, access(sessionDir.path, F_OK) != 0 else { return false }
        do {
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            EngineLog.emitLazy("[SegmentCache] session dir restore failed at \(sessionDir.path): \(error)", category: .session)
            if Self.isOutOfSpace(error) { noteStorageExhausted() }
            return false
        }
        releaseLiveMarker()
        let fd = SessionDirectoryLiveness.acquire(sessionDir: sessionDir, logPrefix: "[SegmentCache]")
        condition.lock()
        lockFD = fd
        condition.unlock()
        EngineLog.emitLazy("[SegmentCache] session dir was deleted underneath a live session; restored (AE#451)",
                       category: .session)
        return true
    }

    @discardableResult
    func store(index: Int, data: Data) -> Bool {
        let fileURL = nextSegmentFileURL(index: index)
        guard admitStagingWrite(path: fileURL, bytes: data.count) else { return false }
        var writeOK = false
        if let memory {
            writeOK = memory.create(fileURL).map { b in
                defer { b.seal() }
                return data.withUnsafeBytes { bytes in bytes.baseAddress.map { b.append($0, count: bytes.count) } ?? true }
            } ?? false
        } else { do {
            try data.write(to: fileURL, options: [.atomic])
            writeOK = true
            noteFileBytes(data.count)
        } catch {
            var finalError: Error? = error
            if restoreSessionDirIfMissing() {
                do {
                    try data.write(to: fileURL, options: [.atomic])
                    finalError = nil
                } catch { finalError = error }
            }
            if let finalError {
                EngineLog.emitLazy("[SegmentCache] write failed seg-\(index): \(finalError)", category: .session)
                if Self.isOutOfSpace(finalError) { noteStorageExhausted() }
                condition.lock(); _lastFailure = .writeFailed; condition.unlock()
            } else {
                writeOK = true
                noteFileBytes(data.count)
            }
        } }
        return finishCommit(
            index: index, fileURL: fileURL, reservationKey: fileURL, byteCount: data.count,
            succeeded: writeOK, stagingPath: nil, videoReach: nil, lineage: nil, isAdopt: false)
    }

    @discardableResult
    func adopt(index: Int, stagingPath: URL, byteCount: Int, videoReach: VideoReach? = nil,
               lineage: SegmentLineage? = nil) -> Bool {
        let fileURL = nextSegmentFileURL(index: index)
        var renameOK = memory?.move(stagingPath, to: fileURL) ?? false
        if memory == nil { do {
            try FileManager.default.moveItem(at: stagingPath, to: fileURL)
            renameOK = true
        } catch {
            if restoreSessionDirIfMissing(),
               (try? FileManager.default.moveItem(at: stagingPath, to: fileURL)) != nil {
                renameOK = true
            } else {
                EngineLog.emitLazy("[SegmentCache] adopt failed seg-\(index): \(error)", category: .session)
                try? FileManager.default.removeItem(at: stagingPath)
                condition.lock(); _lastFailure = .adoptFailed; condition.unlock()
            }
        } }
        return finishCommit(
            index: index, fileURL: fileURL, reservationKey: stagingPath, byteCount: byteCount,
            succeeded: renameOK, stagingPath: stagingPath, videoReach: videoReach, lineage: lineage, isAdopt: true)
    }

    private func finishCommit(
        index: Int, fileURL: URL, reservationKey: URL, byteCount: Int, succeeded: Bool,
        stagingPath: URL?, videoReach: VideoReach?, lineage: SegmentLineage?, isAdopt: Bool
    ) -> Bool {
        condition.lock()
        stagingReservations.removeValue(forKey: reservationKey)
        if let stagingPath {
            if inProgress[index] == stagingPath {
                inProgress.removeValue(forKey: index)
                stagingProgress &+= 1
            }
            if succeeded {
                if sealedFromStaging.updateValue(byteCount, forKey: stagingPath) == nil {
                    sealedStagingOrder.append(stagingPath)
                }
                while sealedStagingOrder.count > Self.sealedStagingMemory {
                    sealedFromStaging.removeValue(forKey: sealedStagingOrder.removeFirst())
                }
            }
        }
        guard !closed else {
            if isAdopt { signalLocked() }
            condition.unlock()
            discard([fileURL])
            return false
        }
        var residentSetChanged = false
        var supersededFile: URL?
        if succeeded {
            clearDiskAdmissionMissIfReachedLocked(index)
            if let oldBytes = entryBytes[index] { _totalBytes -= oldBytes }
            let superseded = entries.updateValue(fileURL, forKey: index)
            residentSetChanged = superseded == nil
            supersededFile = superseded
            entryBytes[index] = byteCount
            _totalBytes += byteCount
            if index > _highestStoredIndex { _highestStoredIndex = index }
            _totalStoredCount &+= 1
            if isAdopt {
                foldCounts.removeValue(forKey: index)
                videoReaches[index] = videoReach
                lineages[index] = lineage
            } else {
                lineages[index] = nil
            }
        }
        let doomed = pruneOutsideWindow()
        if !doomed.isEmpty { residentSetChanged = true }
        let observer = storeObserver
        let parked = _parkedSinceStore
        _parkedSinceStore = false
        signalLocked()
        condition.unlock()
        if let supersededFile { discard([supersededFile]) }
        discard(doomed)
        if residentSetChanged { onResidentSetChanged?() }
        if succeeded { observer?(index, byteCount, parked) }
        return succeeded
    }

    // MARK: - AE#1095 parking

    func detachForParking(into directory: URL) -> ParkedSegments? {
        condition.lock()
        guard memory == nil, !closed, let initData = initSegment, initVersions.isEmpty, !entries.isEmpty else {
            condition.unlock()
            return nil
        }
        let files = entries
        let bytes = entryBytes
        let reaches = videoReaches
        let folds = foldCounts
        let kept = lineages
        entries.removeAll(keepingCapacity: false)
        entryBytes.removeAll(keepingCapacity: false)
        videoReaches.removeAll(keepingCapacity: false)
        lineages.removeAll(keepingCapacity: false)
        _totalBytes = 0
        condition.unlock()

        var moved: [Int: URL] = [:]
        var movedBytes: [Int: Int] = [:]
        for (index, url) in files {
            let target = directory.appendingPathComponent(url.lastPathComponent)
            guard (try? FileManager.default.moveItem(at: url, to: target)) != nil else { continue }
            moved[index] = target
            movedBytes[index] = bytes[index] ?? byteSize(of: target)
        }
        guard !moved.isEmpty else { return nil }
        return ParkedSegments(
            directory: directory, files: moved, bytes: movedBytes,
            reaches: reaches.filter { moved[$0.key] != nil }, foldCounts: folds, initSegment: initData,
            lineages: kept.filter { moved[$0.key] != nil })
    }

    @discardableResult
    func adoptParked(_ parked: ParkedSegments, below frontier: Int) -> (segments: Int, bytes: Int) {
        var moved: [(index: Int, url: URL, bytes: Int)] = []
        for (index, url) in parked.files where index < frontier {
            let target = nextSegmentFileURL(index: index)
            guard (try? FileManager.default.moveItem(at: url, to: target)) != nil else { continue }
            moved.append((index, target, parked.bytes[index] ?? byteSize(of: target)))
        }
        condition.lock()
        guard !closed else {
            condition.unlock()
            for entry in moved { try? FileManager.default.removeItem(at: entry.url) }
            return (0, 0)
        }
        var adoptedBytes = 0
        for entry in moved {
            if let oldBytes = entryBytes[entry.index] { _totalBytes -= oldBytes }
            entries[entry.index] = entry.url
            entryBytes[entry.index] = entry.bytes
            videoReaches[entry.index] = parked.reaches[entry.index]
            lineages[entry.index] = parked.lineages[entry.index]
            _totalBytes += entry.bytes
            adoptedBytes += entry.bytes
            if entry.index > _highestStoredIndex { _highestStoredIndex = entry.index }
            _totalStoredCount &+= 1
        }
        for (index, count) in parked.foldCounts where index < frontier && entries[index] == nil {
            foldCounts[index] = max(foldCounts[index] ?? 0, count)
        }
        if initSegment == nil, !moved.isEmpty {
            initSegment = parked.initSegment
            adoptedParkedInit = true
        }
        let doomed = pruneOutsideWindow()
        signalLocked()
        condition.unlock()
        discard(doomed)
        if !moved.isEmpty { onResidentSetChanged?() }
        return (moved.count, adoptedBytes)
    }

    static func parkedAdoptionFrontier(start: Int, stored: Set<Int>, folded: Set<Int>, planCount: Int) -> Int {
        guard planCount > 0 else { return 0 }
        var index = min(max(0, start), planCount - 1)
        while index < planCount - 1, stored.contains(index) || (index > start && folded.contains(index)) {
            index += 1
        }
        return index
    }

    @discardableResult
    func close(reason: SessionCacheCleanupReason = .sessionStopped) -> SessionCacheCleanupResult {
        condition.lock()
        if closed {
            let prior = _lastCleanupResult
            condition.unlock()
            return prior
        }
        closed = true
        _lastCleanupReason = reason
        let expiryTimer = nativeLiveExpiryTimer
        nativeLiveExpiryTimer = nil
        let dir = sessionDir
        let hadEntries = !entries.isEmpty
        entries.removeAll(keepingCapacity: false)
        entryBytes.removeAll(keepingCapacity: false)
        videoReaches.removeAll(keepingCapacity: false)
        lineages.removeAll(keepingCapacity: false)
        initSegment = nil
        initVersions.removeAll(keepingCapacity: false)
        inProgress.removeAll(keepingCapacity: false)
        stagingReservations.removeAll(keepingCapacity: false)
        sealedFromStaging.removeAll(keepingCapacity: false)
        sealedStagingOrder.removeAll(keepingCapacity: false)
        _totalBytes = 0
        _highestStoredIndex = -1
        _producerParked = false
        _parkedSinceStore = false
        signalLocked()
        let pressureSource = memoryState.pressureSource, checkTimer = memoryState.checkTimer
        memoryState.pressureSource = nil; memoryState.checkTimer = nil
        condition.unlock()

        expiryTimer?.cancel(); pressureSource?.cancel(); checkTimer?.cancel()
        memory?.removeAll()
        releaseLiveMarker()
        let result: SessionCacheCleanupResult
        do {
            if access(dir.path, F_OK) == 0 { try FileManager.default.removeItem(at: dir) }
            result = .succeeded
        } catch {
            result = .failed
            EngineLog.emitLazy("[SegmentCache] session cleanup failed: \(error)", category: .session)
        }
        condition.lock()
        _lastCleanupResult = result
        if result == .failed { _lastFailure = .cleanupFailed }
        condition.unlock()
        if hadEntries { onResidentSetChanged?() }
        return result
    }

    // MARK: - Disk admission

    func admitStagingWrite(path: URL, bytes: Int, waitForConsumer: Bool = false,
                           shouldStop: () -> Bool = { false }) -> Bool {
        let result = stagingWriteAdmission(path: path, bytes: bytes,
                                           waitForConsumer: waitForConsumer, shouldStop: shouldStop)
        if result == .storageExhausted { noteStorageExhausted() }
        return result == .admitted
    }

    static func availableVolumeBytes(at url: URL) -> Int64? {
        let refreshedURL = URL(fileURLWithPath: url.path, isDirectory: url.hasDirectoryPath)
        return (try? refreshedURL.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init)
    }

    private func freeVolumeBytesForAdmission(bytes: Int) -> Int64? {
        guard reusesVolumeCapacity else { return availableVolumeBytes(sessionDir) }
        let now = DispatchTime.now()
        let cached: Int64? = volumeProbe.withLockUnchecked { probe -> Int64? in
            guard var p = probe,
                  Double(now.uptimeNanoseconds &- p.at.uptimeNanoseconds) / 1e9 < Self.volumeCapacityReuseSeconds
            else { return nil }
            p.admittedSince += Int64(bytes)
            probe = p
            return p.free - p.admittedSince + Int64(bytes)
        }
        if let cached { return cached }
        guard let free = availableVolumeBytes(sessionDir) else { return nil }
        volumeProbe.withLockUnchecked { $0 = (now, free, Int64(bytes)) }
        return free
    }

    private func invalidateVolumeCapacityProbe() {
        volumeProbe.withLockUnchecked { $0 = nil }
    }

    func stagingWriteAdmission(path: URL, bytes: Int, waitForConsumer: Bool = false,
                               shouldStop: () -> Bool = { false }) -> SegmentWriteAdmission {
        guard !shouldStop() else { return .cancelled }
        guard hardDiskLimitBytes != nil || freeDiskReserveBytes > 0 else { return .admitted }
        guard bytes >= 0, path.deletingLastPathComponent().standardizedFileURL == sessionDir.standardizedFileURL
        else { return .invalidRequest }
        let limit = hardDiskLimitBytes ?? Int.max
        while !shouldStop() {
            condition.lock()
            guard !closed else { condition.unlock(); return .cancelled }
            let staged = stagingReservations.values.reduce(0, +)
            let own = stagingReservations[path] ?? 0
            guard bytes <= limit, own <= limit - bytes else {
                hardDiskRejectedWrites += 1
                condition.unlock()
                return .storageExhausted
            }
            let need = max(0, _totalBytes + staged - (limit - bytes))
            let doomed = evictHardDiskHistoryLocked(bytesNeeded: need)
            let hasRoom = _totalBytes + staged <= limit - bytes
            condition.unlock()
            discard(doomed)
            if !doomed.isEmpty { onResidentSetChanged?() }
            if hasRoom {
                if freeDiskReserveBytes > 0 {
                    guard let free = freeVolumeBytesForAdmission(bytes: bytes), free >= 0 else {
                        return rejectedForStorage(shouldStop: shouldStop)
                    }
                    let (required, overflow) = Int64(freeDiskReserveBytes).addingReportingOverflow(Int64(bytes))
                    guard !overflow else { return rejectedForStorage(shouldStop: shouldStop) }
                    if free < required {
                        condition.lock()
                        let more = evictHardDiskHistoryLocked(bytesNeeded: Int(required - free))
                        condition.unlock()
                        discard(more)
                        if more.isEmpty { return rejectedForStorage(shouldStop: shouldStop) }
                        invalidateVolumeCapacityProbe()
                        onResidentSetChanged?()
                        continue
                    }
                }
                condition.lock()
                let stillFits = !closed && _totalBytes + stagingReservations.values.reduce(0, +) <= limit - bytes
                if stillFits {
                    stagingReservations[path, default: 0] += bytes
                    condition.unlock()
                    return .admitted
                }
                condition.unlock()
            }
            guard waitForConsumer else { return rejectedForStorage(shouldStop: shouldStop) }
            condition.lock()
            guard !closed else { condition.unlock(); return .cancelled }
            hardDiskWaiters += 1
            _parkedSinceStore = true
            waitWhileFullLocked(0.1)
            hardDiskWaiters -= 1
            condition.unlock()
        }
        return .cancelled
    }

    private func rejectedForStorage(shouldStop: () -> Bool) -> SegmentWriteAdmission {
        guard !shouldStop() else { return .cancelled }
        condition.lock()
        guard !closed else { condition.unlock(); return .cancelled }
        hardDiskRejectedWrites += 1
        condition.unlock()
        return .storageExhausted
    }

    func discardStagingReservation(path: URL) {
        condition.lock()
        stagingReservations.removeValue(forKey: path)
        signalLocked()
        condition.unlock()
    }

    private func evictHardDiskHistoryLocked(bytesNeeded: Int) -> [URL] {
        guard bytesNeeded > 0 else { return [] }
        let lower = max(0, min(currentTargetIndex, fetchFront))
        let upper = max(currentTargetIndex, fetchFront) + max(forwardWindow, PrefetchDiskBudget.minAheadSegments)
        let history = entries.keys.filter { $0 < lower || $0 > upper }.sorted {
            abs($0 - currentTargetIndex) > abs($1 - currentTargetIndex)
        }
        let forwardTail: [Int] = diskAdmissionMissTarget.map { missTarget in
            entries.keys.filter { $0 > missTarget && $0 >= lower && $0 <= upper }.sorted(by: >)
        } ?? []
        var removed = 0
        var doomed: [URL] = []
        for index in history + forwardTail {
            guard removed < bytesNeeded else { break }
            if let (url, bytes) = removeEntryLocked(index) {
                removed += bytes
                doomed.append(url)
            }
        }
        _evictionCount += doomed.count
        return doomed
    }

    // MARK: - Reader side

    func declareTarget(_ index: Int) {
        let picture = memory == nil ? nil : memoryState.pictureIndexProvider?()
        condition.lock()
        memoryState.picture = picture
        var doomed: [URL] = []
        let backwardDiskCacheMiss = (hardDiskLimitBytes != nil || freeDiskReserveBytes > 0)
            && currentTargetIndex >= 0 && index < currentTargetIndex && entries[index] == nil
        if backwardDiskCacheMiss {
            fetchFloor = index
            fetchFront = index
            diskAdmissionMissTarget = index
        } else {
            if diskAdmissionMissTarget != nil, index > fetchFront + 1 { diskAdmissionMissTarget = nil }
            if index > fetchFront + 1 || index < fetchFront - backwardWindow {
                fetchFloor = index
                fetchFront = index
            } else {
                fetchFront = max(fetchFront, index)
            }
        }
        if index != currentTargetIndex {
            currentTargetIndex = index
            doomed = pruneOutsideWindow()
            signalLocked()
        }
        condition.unlock()
        discard(doomed)
        if !doomed.isEmpty { onResidentSetChanged?() }
    }

    private func clearDiskAdmissionMissIfReachedLocked(_ index: Int) {
        if let missTarget = diskAdmissionMissTarget, index >= missTarget { diskAdmissionMissTarget = nil }
    }

    func peek(index: Int) -> Data? {
        guard let url = peekURL(index: index) else { return nil }
        return readOrDrop(index: index, url: url)
    }

    /// The file a segment can be read from. Nil where it is held in memory.
    func fileURL(index: Int) -> URL? { memory == nil ? peekURL(index: index) : nil }

    /// The name of a stored segment. A path only outside memory mode (`fileURL(index:)`).
    func peekURL(index: Int) -> URL? {
        condition.lock()
        let fileURL = entries[index]
        condition.unlock()
        guard let url = fileURL else { return nil }
        guard isPresent(url) else {
            dropVanishedEntry(index: index, url: url)
            return nil
        }
        return url
    }

    private func dropVanishedEntry(index: Int, url: URL) {
        condition.lock()
        guard entries[index] == url else { condition.unlock(); return }
        _ = removeEntryLocked(index)
        signalLocked()
        condition.unlock()
        if let memory {
            memory.remove(url)
            onResidentSetChanged?()
            EngineLog.emitLazy("[SegmentCache] seg-\(index) was reclaimed by the system; entry dropped", category: .session)
            return
        }
        EngineLog.emitLazy("[SegmentCache] seg-\(index) vanished from disk; entry dropped (AE#451)", category: .session)
    }

    var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    func fetch(index: Int, timeout: TimeInterval = 15.0) -> Data? {
        condition.lock()
        if let url = entries[index] {
            condition.unlock()
            return readOrDrop(index: index, url: url)
        }
        guard !closed else { condition.unlock(); return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while !closed, entries[index] == nil {
            if !condition.wait(until: deadline) { break }
        }
        let fileURL = entries[index]
        condition.unlock()
        return fileURL.flatMap { readOrDrop(index: index, url: $0) }
    }

    // MARK: - Progressive delivery

    func beginInProgress(index: Int, stagingPath: URL) {
        condition.lock()
        if !closed {
            inProgress[index] = stagingPath
            signalLocked()
        }
        condition.unlock()
    }

    func abandonInProgress(index: Int) {
        condition.lock()
        if inProgress.removeValue(forKey: index) != nil {
            stagingProgress &+= 1
            signalLocked()
        }
        condition.unlock()
    }

    func noteStagingGrew() {
        condition.lock()
        stagingProgress &+= 1
        if stagingProgressWaiters > 0 { condition.broadcast() }
        condition.unlock()
    }

    func stagingProgressMark() -> UInt64 {
        condition.lock(); defer { condition.unlock() }
        return stagingProgress
    }

    var hasParkedProgressiveReader: Bool {
        condition.lock(); defer { condition.unlock() }
        return stagingProgressWaiters > 0
    }

    func waitForStagingProgress(after mark: UInt64, timeout: TimeInterval) {
        condition.lock()
        defer { condition.unlock() }
        guard stagingProgress == mark, !closed else { return }
        stagingProgressWaiters += 1
        defer { stagingProgressWaiters -= 1 }
        _ = condition.wait(until: Date().addingTimeInterval(timeout))
    }

    func inProgressState(index: Int, stagingPath: URL) -> InProgressState {
        condition.lock(); defer { condition.unlock() }
        if inProgress[index] == stagingPath { return .writing }
        if let bytes = sealedFromStaging[stagingPath] { return .sealed(bytes: bytes) }
        return .abandoned
    }

    func fetchSource(index: Int, timeout: TimeInterval, progressive: Bool,
                     whileTarget: Bool = false) -> SegmentSource? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while true {
            if let url = entries[index] {
                condition.unlock()
                return readOrDrop(index: index, url: url).map { .data($0) }
            }
            if closed || (whileTarget && currentTargetIndex != index) {
                condition.unlock()
                return nil
            }
            if progressive, let staging = inProgress[index] {
                condition.unlock()
                if let reader = ProgressiveSegmentReader(cache: self, index: index, stagingPath: staging) {
                    return .progressive(reader)
                }
                condition.lock()
                if inProgress[index] == staging { inProgress.removeValue(forKey: index) }
                continue
            }
            if !condition.wait(until: deadline) {
                condition.unlock()
                return nil
            }
        }
    }

    private func readOrDrop(index: Int, url: URL) -> Data? {
        guard let data = readMapped(url) else {
            dropVanishedEntry(index: index, url: url)
            return nil
        }
        return data
    }

    func peekInitWithGeneration() -> (data: Data, generation: UInt64)? {
        condition.lock(); defer { condition.unlock() }
        return initSegment.map { ($0, initGeneration) }
    }

    func fetchInit(timeout: TimeInterval = 15.0) -> Data? {
        condition.lock(); defer { condition.unlock() }
        if let i = initSegment { return i }
        if closed { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while !closed, initSegment == nil {
            if !condition.wait(until: deadline) { break }
        }
        return initSegment
    }

    func awaitFetchHighWater(reaching target: Int, timeout: TimeInterval = 1.0,
                             after generation: UInt64? = nil, shouldWake: () -> Bool = { false }) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if currentTargetIndex >= target { return true }
        if closed || shouldWake() { return false }
        if let generation, changeGeneration != generation { return false }
        _parkedSinceStore = true
        waitWhileFullLocked(timeout)
        return currentTargetIndex >= target
    }

    func evictBelow(_ cutoff: Int) {
        condition.lock()
        var doomed: [URL] = []
        for index in Array(entries.keys) where index < cutoff {
            if let (url, _) = removeEntryLocked(index, fallbackStat: true) { doomed.append(url) }
        }
        _evictionCount += doomed.count
        if !doomed.isEmpty { signalLocked() }
        condition.unlock()
        discard(doomed)
        if !doomed.isEmpty { onResidentSetChanged?() }
    }

    func diskBytes() -> Int64 {
        guard memory == nil else { return 0 }
        condition.lock()
        let urls = Array(entries.values)
        condition.unlock()
        var total: Int64 = 0
        for url in urls { total += Int64(byteSize(of: url)) }
        return total
    }

    func wakeWaiters() { withCondition { signalLocked() } }

    // MARK: - Diagnostics & Residency

    var targetIndex: Int { withCondition { currentTargetIndex } }
    var producerParked: Bool { withCondition { _producerParked } }
    var lastCleanupReason: SessionCacheCleanupReason? { withCondition { _lastCleanupReason } }
    var lastFailure: SessionCacheFailureReason? { withCondition { _lastFailure } }
    var highestStoredIndex: Int { withCondition { _highestStoredIndex } }
    var totalStoredCount: Int { withCondition { _totalStoredCount } }
    var parkedSinceLastStore: Bool { withCondition { _parkedSinceStore } }
    var count: Int { withCondition { entries.count } }
    var totalBytes: Int { withCondition { _totalBytes } }
    var forwardBytes: Int { withCondition { currentForwardBytes() } }
    var highestResidentIndex: Int? { withCondition { entries.keys.max() } }
    var meanEntryBytes: Int? { withCondition { (!entries.isEmpty && _totalBytes > 0) ? _totalBytes / entries.count : nil } }

    func status(route: SessionCacheRoute, requestedBudgetBytes: Int?, baseEffectiveBudgetBytes: Int,
                volumeSafetyLimitBytes: Int?, capability: SessionCacheCapability = .active) -> SessionCacheStatus {
        withCondition { () -> SessionCacheStatus in
            let lo = currentTargetIndex - backwardWindow, hi = max(currentTargetIndex + forwardWindow, _highestStoredIndex)
            var hardFloor = 0
            for (index, bytes) in entryBytes where index >= lo && index <= hi { hardFloor += bytes }
            return SessionCacheStatus(
                route: route, capability: closed ? .inactive : capability, requestedBudgetBytes: requestedBudgetBytes,
                volumeSafetyLimitBytes: volumeSafetyLimitBytes, baseEffectiveBudgetBytes: baseEffectiveBudgetBytes,
                playbackSafeFloorBytes: hardFloor, effectiveBudgetBytes: max(baseEffectiveBudgetBytes, hardFloor),
                currentResidentBytes: _totalBytes, currentForwardBytes: currentForwardBytes(),
                forwardWindowSegments: forwardWindow, backwardWindowSegments: backwardWindow,
                producerParked: _producerParked, evictionCount: _evictionCount,
                hardWindowFloorExceeded: hardFloor > baseEffectiveBudgetBytes,
                cleanupReason: _lastCleanupReason, cleanupResult: _lastCleanupResult, lastFailure: _lastFailure,
                hardLimitBytes: hardDiskLimitBytes, stagingBytes: stagingReservations.values.reduce(0, +),
                freeDiskReserveBytes: freeDiskReserveBytes, rejectedDiskWrites: hardDiskRejectedWrites,
                diskAdmissionWaiting: hardDiskWaiters > 0, isHeldInMemory: memory != nil)
        }
    }

    func foldCount(_ index: Int) -> Int { withCondition { foldCounts[index] ?? 0 } }
    func audioLeadIn(_ index: Int) -> Double? { withCondition { entries[index] != nil ? lineages[index]?.audioLeadInSeconds : nil } }
    func videoReach(_ index: Int) -> VideoReach? { withCondition { entries[index] != nil ? videoReaches[index] : nil } }

    func noteFolded(_ indices: Range<Int>) {
        guard !indices.isEmpty else { return }
        withCondition { for index in indices where entries[index] == nil { foldCounts[index, default: 0] += 1 } }
    }

    func indexRange() -> (Int, Int)? {
        withCondition { entries.isEmpty ? nil : (entries.keys.min()!, entries.keys.max()!) }
    }

    func residentIndexRanges() -> [ClosedRange<Int>] {
        withCondition { () -> [ClosedRange<Int>] in
            dropReclaimedLocked()
            let indexes = entries.keys.sorted()
            guard let first = indexes.first else { return [] }
            var ranges: [ClosedRange<Int>] = [], lower = first, upper = first
            for index in indexes.dropFirst() {
                if index == upper + 1 { upper = index } else { ranges.append(lower...upper); lower = index; upper = index }
            }
            ranges.append(lower...upper)
            return ranges
        }
    }

    func contiguousForwardFrontier(from startIdx: Int) -> Int { withCondition { dropReclaimedLocked(); return frontierLocked(from: startIdx) } }
    func contiguousForwardFrontier(fromPlayhead playheadIdx: Int) -> Int {
        withCondition { frontierLocked(from: playheadIdx >= fetchFloor ? max(playheadIdx, currentTargetIndex) : playheadIdx) }
    }
    private func frontierLocked(from startIdx: Int) -> Int { var k = startIdx; while entries[k] != nil { k += 1 }; return k - 1 }
    func contiguousBackwardFloor(from topIdx: Int) -> Int {
        withCondition { () -> Int in var k = topIdx; while entries[k] != nil { k -= 1 }; return k + 1 }
    }
    func setStoreObserver(_ observer: (@Sendable (Int, Int, Bool) -> Void)?) { withCondition { storeObserver = observer } }

    func keepableResidentRun(from index: Int, axis: SegmentLineage.Axis, through limit: Int = .max) -> KeepableRun? {
        withCondition { () -> KeepableRun? in
            func qualifies(_ k: Int) -> Bool { lineages[k].map { !$0.opensEpoch && $0.axis == axis } ?? false }
            dropReclaimedLocked()
            guard entries[index] != nil, qualifies(index) else { return nil }
            var k = index + 1
            while k <= limit, entries[k] != nil {
                if !qualifies(k) { return KeepableRun(frontier: k - 1, breaker: k) }
                k += 1
            }
            return KeepableRun(frontier: k - 1, breaker: nil)
        }
    }

    @discardableResult
    func dropForRecut(index: Int) -> Bool {
        let removed = withCondition { () -> URL? in
            guard !closed, currentTargetIndex < index, let (url, _) = removeEntryLocked(index) else { return nil }
            _evictionCount += 1; signalLocked(); return url
        }
        guard let url = removed else { return false }
        discard([url]); onResidentSetChanged?()
        return true
    }

    /// - Parameter parksPump: The pump waits by choice. How fast it goes on then says nothing about the source.
    /// - Parameter isFull: The pump waits because enough is stored.
    func awaitChange(timeout: TimeInterval, after generation: UInt64? = nil, parksPump: Bool = false, isFull: Bool = false,
                     shouldWake: () -> Bool = { false }) {
        withCondition { () -> Void in
            if parksPump { _parkedSinceStore = true }
            guard !closed, !shouldWake() else { return }
            if let generation, changeGeneration != generation { return }
            if isFull { waitWhileFullLocked(timeout) } else { _ = condition.wait(until: Date().addingTimeInterval(timeout)) }
        }
    }

    private static func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1e9
    }

    private func waitWhileFullLocked(_ timeout: TimeInterval) {
        let since = DispatchTime.now()
        fullWaitSince = since
        _ = condition.wait(until: Date().addingTimeInterval(timeout))
        fullWaitSince = nil
        fullWaitSeconds += Self.seconds(since: since)
    }

    /// How long this session's producers have waited because enough was stored, a wait still running included.
    var bufferFullWaitSeconds: Double {
        withCondition { fullWaitSeconds + (fullWaitSince.map { Self.seconds(since: $0) } ?? 0) }
    }

    /// Segment bytes written to storage in this session, discarded segments included.
    var fileBytesWritten: Int64 { fileBytes.withLock { $0 } }
    func noteFileBytes(_ count: Int) { fileBytes.withLock { $0 += Int64(count) } }

    func resetHighWaterForRestart() { withCondition { _highestStoredIndex = -1 } }

    func awaitPrefetchDiskHeadroom(head: Int, budgetBytes: Int, timeout: TimeInterval = 1.0,
                                   shouldWake: () -> Bool = { false }) -> Bool {
        withCondition { () -> Bool in
            if !shouldParkLocked(head: head, budgetBytes: budgetBytes) { _producerParked = false; return true }
            if closed || shouldWake() { _producerParked = false; return false }
            _producerParked = true; _parkedSinceStore = true
            waitWhileFullLocked(timeout)
            let released = !shouldParkLocked(head: head, budgetBytes: budgetBytes)
            _producerParked = !released
            return released
        }
    }

    private func shouldParkLocked(head: Int, budgetBytes: Int) -> Bool {
        PrefetchDiskBudget.shouldPark(forwardBytes: currentForwardBytes(), budgetBytes: budgetBytes,
                                      head: head, consumerTarget: currentTargetIndex)
    }

    var totalBytesLocked: Int { _totalBytes }
    var isClosedLocked: Bool { closed }

    private func currentForwardBytes() -> Int { entryBytes.reduce(0) { $0 + ($1.key >= currentTargetIndex ? $1.value : 0) } }

    // MARK: - Native Live DVR Retention

    func startNativeLiveDVRExpiryChecks() {
        withCondition { () -> Void in
            guard !closed, nativeLiveDVRPolicy != nil, nativeLiveExpiryTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: nativeLiveExpiryQueue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in _ = self?.reconcileExpiredNativeLiveDVRRetention() }
            nativeLiveExpiryTimer = timer; timer.resume()
        }
    }

    @discardableResult
    func reconcileExpiredNativeLiveDVRRetention(headroomCap: Int? = nil) -> Bool {
        let (hasHeadroom, doomed) = withCondition { () -> (Bool, [URL]) in
            guard !closed else { return (false, []) }
            let doomed = (nativeLiveDVRPolicy?.snapshot?.retentionBytes == 0) ? pruneOutsideWindow() : []
            if !doomed.isEmpty { signalLocked() }
            return (headroomCap.map { entries.count < $0 } ?? true, doomed)
        }
        discard(doomed)
        if !doomed.isEmpty { onResidentSetChanged?() }
        return hasHeadroom
    }

    func applyNativeLiveRetentionFloor(_ floor: Int) {
        let doomed = withCondition { () -> [URL] in
            nativeLiveRetentionFloor = max(nativeLiveRetentionFloor, floor)
            let d = pruneOutsideWindow(); signalLocked(); return d
        }
        discard(doomed)
        if !doomed.isEmpty { onResidentSetChanged?() }
    }

    private func isNativeLiveMandatory(_ index: Int) -> Bool {
        let consumer = currentTargetIndex >= 0 && index >= currentTargetIndex - backwardWindow && index <= currentTargetIndex + forwardWindow
        return consumer || index > _highestStoredIndex - LiveWindowSizing.minSafeSegments
    }
    var nativeLiveMandatoryBytes: Int { withCondition { entryBytes.reduce(0) { $0 + (isNativeLiveMandatory($1.key) ? $1.value : 0) } } }

    // MARK: - Internal

    func removeEntryLocked(_ index: Int, fallbackStat: Bool = false) -> (URL, Int)? {
        guard let url = entries.removeValue(forKey: index) else { return nil }
        let bytes = entryBytes.removeValue(forKey: index) ?? (fallbackStat ? byteSize(of: url) : 0)
        _totalBytes -= bytes; videoReaches.removeValue(forKey: index); lineages.removeValue(forKey: index)
        return (url, bytes)
    }

    func noteEvictionsLocked(_ count: Int) { _evictionCount += count }
    func residentSetChanged() { onResidentSetChanged?() }

    /// Releases evicted segments. Outside the lock: a file is deleted, or memory goes back to the system.
    func discard(_ names: [URL]) {
        for name in names { if let memory { memory.remove(name) } else { try? FileManager.default.removeItem(at: name) } }
    }

    private func isPresent(_ url: URL) -> Bool {
        if let memory { return memory.buffer(url)?.isIntact ?? false }
        return access(url.path, F_OK) == 0
    }

    private func pruneOutsideWindow() -> [URL] {
        if memory != nil { return pruneMemoryLocked() }
        if let limits = nativeLiveDVRPolicy?.snapshot {
            var keptBytes = entryBytes.reduce(0) { $0 + (isNativeLiveMandatory($1.key) ? $1.value : 0) }
            var doomed: [URL] = []
            for index in entries.keys.sorted(by: >) where !isNativeLiveMandatory(index) {
                let bytes = entryBytes[index] ?? 0
                if index >= nativeLiveRetentionFloor && bytes <= max(0, limits.retentionBytes - keptBytes) { keptBytes += bytes }
                else if let (url, _) = removeEntryLocked(index) { doomed.append(url) }
            }
            return doomed
        }
        let lo = currentTargetIndex - backwardWindow, hi = max(currentTargetIndex + forwardWindow, _highestStoredIndex)
        var doomed: [URL] = []
        if retentionBudgetBytes > 0 {
            var extras: [(index: Int, bytes: Int)] = [], keptBytes = 0
            for (k, _) in entries {
                let bytes = entryBytes[k] ?? 0
                if k < lo || k > hi { extras.append((k, bytes)) } else { keptBytes += bytes }
            }
            guard !extras.isEmpty else { return [] }
            extras.sort { abs($0.index - currentTargetIndex) < abs($1.index - currentTargetIndex) }
            for (k, bytes) in extras {
                if keptBytes + bytes <= retentionBudgetBytes { keptBytes += bytes }
                else if let (url, _) = removeEntryLocked(k) { doomed.append(url) }
            }
            _evictionCount += doomed.count
            return doomed
        }
        for k in Array(entries.keys) where k < lo || k > hi {
            if let (url, _) = removeEntryLocked(k, fallbackStat: true) { doomed.append(url) }
        }
        _evictionCount += doomed.count
        return doomed
    }

    private func readMapped(_ url: URL) -> Data? {
        if let memory { return memory.buffer(url)?.read() }
        do { return try Data(contentsOf: url, options: [.alwaysMapped, .uncached]) } catch {
            EngineLog.emitLazy("[SegmentCache] mmap read failed \(url.lastPathComponent): \(error)", category: .session)
            return nil
        }
    }
    private func byteSize(of url: URL) -> Int {
        if let memory { return memory.buffer(url)?.count ?? 0 }
        var st = stat(); return stat(url.path, &st) == 0 ? Int(st.st_size) : 0
    }
}

enum SegmentSource { case data(Data), progressive(ProgressiveSegmentReader) }

/// Reads a segment while its producer is still writing it, from a staging file or from memory.
final class ProgressiveSegmentReader: @unchecked Sendable {
    let index: Int, stagingPath: URL
    private let fd: Int32, buffer: SegmentBuffer?; private weak var cache: SegmentCache?
    private(set) var offset: Int64 = 0
    private var scratch: UnsafeMutableRawBufferPointer?
    enum Next: Equatable { case bytes(Data), finished, abandoned, cancelled }
    static let fallbackWaitSeconds: TimeInterval = 0.25

    init?(cache: SegmentCache, index: Int, stagingPath: URL, bypassesFileCache: Bool = SegmentFileCaching.isActive) {
        if let memory = cache.memory {
            guard let buffer = memory.buffer(stagingPath), buffer.pin() else { return nil }
            self.fd = -1; self.buffer = buffer
        } else {
            let fd = open(stagingPath.path, O_RDONLY)
            guard fd >= 0 else { return nil }
            SegmentFileCaching.bypass(fd, when: bypassesFileCache)
            self.fd = fd; self.buffer = nil
        }
        self.cache = cache; self.index = index; self.stagingPath = stagingPath
    }
    deinit { if fd >= 0 { close(fd) }; buffer?.unpin(); scratch?.deallocate() }

    private var availableBytes: Int64 {
        if let buffer { return Int64(buffer.count) }
        var st = stat()
        return fstat(fd, &st) == 0 ? Int64(st.st_size) : 0
    }

    private func read(maxBytes: Int) -> Data? {
        let available = availableBytes
        guard available > offset else { return nil }
        if let buffer { return buffer.read(from: Int(offset), maxBytes: maxBytes) }
        let target = scratchBuffer(capacity: maxBytes)
        let count = pread(fd, target.baseAddress, Int(min(Int64(maxBytes), available - offset)), off_t(offset))
        return count > 0 ? Data(bytesNoCopy: target.baseAddress!, count: count, deallocator: .none) : nil
    }

    func next(maxBytes: Int = 256 * 1024, pollInterval: TimeInterval = ProgressiveSegmentReader.fallbackWaitSeconds,
              idleTimeout: TimeInterval = 60, isCancelled: (() -> Bool)? = nil) -> Next {
        let deadline = Date().addingTimeInterval(idleTimeout)
        while true {
            let mark = cache?.stagingProgressMark() ?? 0
            if let data = read(maxBytes: maxBytes) { offset += Int64(data.count); return .bytes(data) }
            switch cache?.inProgressState(index: index, stagingPath: stagingPath) ?? .abandoned {
            case .writing: break
            case .sealed(let bytes):
                if offset >= Int64(bytes) { return .finished }
                if availableBytes > offset { continue }
                return .abandoned
            case .abandoned:
                if let sealedBytes = sealedSizeOfStoredFile() {
                    if offset >= sealedBytes { return .finished }
                    continue
                }
                return .abandoned
            }
            if isCancelled?() == true { return .cancelled }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, let cache else { return .abandoned }
            cache.waitForStagingProgress(after: mark, timeout: min(pollInterval, remaining))
        }
    }

    private func scratchBuffer(capacity: Int) -> UnsafeMutableRawBufferPointer {
        if let scratch, scratch.count >= capacity { return scratch }
        scratch?.deallocate()
        let fresh = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, capacity), alignment: 16)
        scratch = fresh; return fresh
    }

    private func sealedSizeOfStoredFile() -> Int64? {
        guard let url = cache?.peekURL(index: index) else { return nil }
        if let buffer { return cache?.memory?.buffer(url) === buffer ? Int64(buffer.count) : nil }
        var held = stat(), stored = stat()
        guard fstat(fd, &held) == 0, stat(url.path, &stored) == 0,
              held.st_dev == stored.st_dev, held.st_ino == stored.st_ino else { return nil }
        return Int64(stored.st_size)
    }

    func readToEnd() -> Data? {
        var all = Data()
        while true {
            switch next() {
            case .bytes(let d): all.append(d)
            case .finished: return all
            case .abandoned, .cancelled: return nil
            }
        }
    }
}

/// AE#1109 / AE#1211: producer axis and audio lead-in metadata carried with each stored segment.
struct SegmentLineage: Equatable, Sendable {
    struct Axis: Equatable, Sendable { let videoShiftPts: Int64; let audioShiftPts: Int64; let audioDelaySeconds: Double }
    let axis: Axis; let opensEpoch: Bool; var audioLeadInSeconds: Double = 0
}
