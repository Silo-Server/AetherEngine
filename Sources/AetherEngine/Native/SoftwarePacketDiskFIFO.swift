import Darwin
import Foundation
import os

/// Shared cursor, generation, counter, and failure-latch bookkeeping for disk and memory FIFOs.
struct SoftwarePacketFIFOBookkeeping: Sendable {
    var generation = UUID(), oldestChunkID: UInt64 = 0, headID: UInt64 = 0, headOffset: UInt64 = 0
    var recordCount = 0, payloadBytes = 0, writtenRecordCount = 0, writtenPayloadBytes = 0
    var isClosed = false, failure: (any Error)?

    func requireUsable() throws { guard !isClosed else { throw SoftwarePacketDiskFIFO.Failure.closed }; if let failure { throw failure } }
    static func checkedSum(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (sum, ov) = lhs.addingReportingOverflow(rhs); guard !ov else { throw SoftwarePacketDiskFIFO.Failure.capacityExceeded }; return sum
    }
    func validateAppendCapacity(payloadBytes d: Int) throws {
        _ = try Self.checkedSum(recordCount, 1); _ = try Self.checkedSum(payloadBytes, d)
        _ = try Self.checkedSum(writtenRecordCount, 1); _ = try Self.checkedSum(writtenPayloadBytes, d)
    }
    func makeCursor(chunkID: UInt64, offset: UInt64) -> SoftwarePacketDiskFIFO.Cursor {
        .init(chunkID: chunkID, generation: generation, offset: offset, recordIndex: writtenRecordCount, payloadPrefix: writtenPayloadBytes)
    }
    mutating func commitAppend(payloadBytes d: Int) { recordCount += 1; payloadBytes += d; writtenRecordCount += 1; writtenPayloadBytes += d }
    mutating func commitPop(payloadBytes d: Int) { recordCount -= 1; payloadBytes -= d }
    func validate(_ c: SoftwarePacketDiskFIFO.Cursor, chunkCount: Int, tailID: UInt64) throws {
        guard c.generation == generation, chunkCount > 0, c.chunkID >= oldestChunkID, c.chunkID <= tailID,
              c.recordIndex >= 0, c.recordIndex < writtenRecordCount, c.payloadPrefix >= 0, c.payloadPrefix <= writtenPayloadBytes else {
            throw SoftwarePacketDiskFIFO.Failure.invalidCursor
        }
    }
    mutating func applyRestore(_ c: SoftwarePacketDiskFIFO.Cursor) {
        headID = c.chunkID; headOffset = c.offset; recordCount = writtenRecordCount - c.recordIndex; payloadBytes = writtenPayloadBytes - c.payloadPrefix
    }
    func snapshot(diskByteCount: Int, chunkCount: Int) -> SoftwarePacketDiskFIFO.Snapshot {
        .init(count: recordCount, byteCount: payloadBytes, diskByteCount: diskByteCount, chunkCount: chunkCount,
              oldestRetainedChunkID: chunkCount > 0 ? oldestChunkID : nil, isClosed: isClosed, hasFailure: failure != nil)
    }
    mutating func resetCounters() {
        generation = UUID(); oldestChunkID = 0; headID = 0; headOffset = 0; recordCount = 0; payloadBytes = 0; writtenRecordCount = 0; writtenPayloadBytes = 0
    }
}

/// Session-owned, disk-backed FIFO with lock-free concurrent producer/consumer disk I/O.
/// Strict lock order: `writeLock` -> `readLock` -> `trimLock` -> `stateLock`.
final class SoftwarePacketDiskFIFO: @unchecked Sendable {
    struct Cursor: Hashable, Sendable { let chunkID: UInt64, generation: UUID, offset: UInt64, recordIndex: Int, payloadPrefix: Int }
    typealias StaleSweepResult = SessionDirectoryLiveness.SweepResult
    struct Snapshot: Sendable {
        let count: Int, byteCount: Int, diskByteCount: Int, chunkCount: Int
        var residentByteCount: Int { diskByteCount }
        let oldestRetainedChunkID: UInt64?, isClosed: Bool, hasFailure: Bool
    }
    enum Failure: Error, Equatable { case invalidChunkTarget, closed, corruptRecord, capacityExceeded, sessionLeaseLost, invalidCursor }
    private struct DiskIOError: Error { let underlying: any Error }
    private struct State: Sendable {
        var book = SoftwarePacketFIFOBookkeeping()
        var tailID: UInt64 = 0, tailBytes: UInt64 = 0, sealedHeadBytes: UInt64?, diskBytes = 0, chunkCount = 0, pendingChunkID: UInt64?
        mutating func resetAll() { book.resetCounters(); tailID = 0; tailBytes = 0; sealedHeadBytes = nil; diskBytes = 0; chunkCount = 0; pendingChunkID = nil }
    }

    static let directoryPrefix = "aether-software-packets-"
    static var defaultParentDirectory: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("aether-software-packets", isDirectory: true) }
    private static let staleSweepQueue = DispatchQueue(label: "aether.software-packet-stale-sweep", qos: .utility)
    private static let lastDefaultSweep = OSAllocatedUnfairLock<Date?>(initialState: nil)
    private static let staleSweepInterval: TimeInterval = 600, maxRetainedScratchBytes = 1 << 20

    let storageDirectory: URL, staleSweepResult: StaleSweepResult
    private let chunkTargetBytes: Int
    var retainsConsumedPackets: Bool { true }
    private let writeLock = NSLock(), readLock = NSLock(), trimLock = NSLock()
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private var writerFD: Int32 = -1, readerFD: Int32 = -1, readerChunkID: UInt64 = 0, leaseFD: Int32 = -1
    private var readScratch = UnsafeMutableRawBufferPointer(start: nil, count: 0)

    /// Sweeps stale dirs asynchronously off the startup path when `now` is nil; sync when explicit `now` is passed.
    init(chunkTargetBytes: Int = 4 * 1024 * 1024, parentDirectory: URL = SoftwarePacketDiskFIFO.defaultParentDirectory,
         now: Date? = nil, leaseAcquisition: ((URL) throws -> Int32)? = nil) throws {
        guard chunkTargetBytes >= 8 else { throw Failure.invalidChunkTarget }
        self.chunkTargetBytes = chunkTargetBytes
        let isDefaultParent = parentDirectory.standardizedFileURL == Self.defaultParentDirectory.standardizedFileURL
        if isDefaultParent { try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true) }
        storageDirectory = parentDirectory.appendingPathComponent("\(Self.directoryPrefix)\(UUID().uuidString)", isDirectory: true)
        guard mkdir(storageDirectory.path, 0o700) == 0 else { throw Self.posixError() }
        do {
            leaseFD = try (leaseAcquisition ?? SessionDirectoryLiveness.acquireExclusive)(storageDirectory)
            guard leaseFD >= 0 else { throw Failure.sessionLeaseLost }
        } catch { try? FileManager.default.removeItem(at: storageDirectory); Self.closeFD(&leaseFD); throw error }
        let session = storageDirectory.lastPathComponent
        if let now { staleSweepResult = Self.sweepStaleSessionDirs(parentDirectory: parentDirectory, currentSession: session, now: now) }
        else {
            staleSweepResult = StaleSweepResult(inspectedCount: 0, removedCount: 0, failureCount: 0)
            Self.scheduleStaleSweep(parentDirectory: parentDirectory, currentSession: session, throttleDefault: isDefaultParent)
        }
    }
    deinit { try? close(); Self.closeFD(&leaseFD); deallocateReadScratch() }

    var snapshot: Snapshot { stateLock.withLockUnchecked { $0.book.snapshot(diskByteCount: $0.diskBytes, chunkCount: $0.chunkCount) } }
    @discardableResult func append(_ data: Data) throws -> Cursor { try data.withUnsafeBytes { try appendParts($0) } }

    /// Writes up to 4 body segments in one `writev` with zero intermediate payload copy.
    @discardableResult func appendParts(
        _ p0: UnsafeRawBufferPointer, _ p1: UnsafeRawBufferPointer = .init(start: nil, count: 0),
        _ p2: UnsafeRawBufferPointer = .init(start: nil, count: 0), _ p3: UnsafeRawBufferPointer = .init(start: nil, count: 0)
    ) throws -> Cursor {
        writeLock.lock(); defer { writeLock.unlock() }
        try stateLock.withLockUnchecked { try $0.book.requireUsable() }
        return try withFailureLatch {
            let bodyBytes = try SoftwarePacketFIFOBookkeeping.checkedSum(
                try SoftwarePacketFIFOBookkeeping.checkedSum(p0.count, p1.count),
                try SoftwarePacketFIFOBookkeeping.checkedSum(p2.count, p3.count))
            let recordBytes = try SoftwarePacketFIFOBookkeeping.checkedSum(bodyBytes, 8)
            let plan = try stateLock.withLockUnchecked { s -> (id: UInt64, isFirst: Bool, roll: Bool, cursor: Cursor) in
                try s.book.requireUsable(); try s.book.validateAppendCapacity(payloadBytes: bodyBytes)
                _ = try SoftwarePacketFIFOBookkeeping.checkedSum(s.diskBytes, recordBytes)
                let isFirst = s.chunkCount == 0
                let roll = !isFirst && s.tailBytes > 0 && UInt64(recordBytes) > UInt64(chunkTargetBytes) - min(s.tailBytes, UInt64(chunkTargetBytes))
                if roll, s.tailID == UInt64.max { throw Failure.capacityExceeded }
                let targetID: UInt64 = isFirst ? 0 : (roll ? s.tailID + 1 : s.tailID)
                let targetOffset: UInt64 = (isFirst || roll) ? 0 : s.tailBytes
                if isFirst || roll { s.pendingChunkID = targetID }
                return (targetID, isFirst, roll, s.book.makeCursor(chunkID: targetID, offset: targetOffset))
            }
            if plan.isFirst || plan.roll {
                Self.closeFD(&writerFD)
                let fd = Darwin.open(chunkURL(plan.id).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Self.posixError() }; writerFD = fd
            }
            guard writerFD >= 0 else { throw Failure.corruptRecord }
            try Self.writeParts(p0, p1, p2, p3, totalBodyBytes: bodyBytes, to: writerFD)
            try stateLock.withLockUnchecked { s in
                try s.book.requireUsable()
                if plan.isFirst { s.book.oldestChunkID = 0; s.book.headID = 0; s.tailID = 0; s.chunkCount = 1 }
                else if plan.roll { if s.book.headID == s.tailID { s.sealedHeadBytes = s.tailBytes }; s.tailID += 1; s.tailBytes = 0; s.chunkCount += 1 }
                s.pendingChunkID = nil; s.tailBytes += UInt64(recordBytes); s.diskBytes += recordBytes; s.book.commitAppend(payloadBytes: bodyBytes)
            }
            return plan.cursor
        }
    }

    func pop() throws -> Data? {
        try popReader { len, readAt in
            guard len > 0 else { return Data() }
            var data = Data(count: len); try data.withUnsafeMutableBytes { try readAt($0, 0) }; return data
        }
    }

    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? {
        try popReader { len, readAt in
            guard len > 0 else { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
            let scratch = ensureReadScratch(capacity: len)
            defer { if readScratch.count > Self.maxRetainedScratchBytes { deallocateReadScratch() } }
            let slice = UnsafeMutableRawBufferPointer(start: scratch.baseAddress, count: len)
            try readAt(slice, 0); return try body(UnsafeRawBufferPointer(slice))
        }
    }

    /// Direct-read primitive allowing FFmpeg to `pread` straight into an `AVBufferRef` outside `stateLock`.
    func popReader<T>(_ body: (_ length: Int, _ readAt: (UnsafeMutableRawBufferPointer, Int) throws -> Void) throws -> T) throws -> T? {
        readLock.lock(); defer { readLock.unlock() }
        let step = try stateLock.withLockUnchecked { s -> (headID: UInt64, headOffset: UInt64, limit: UInt64?, isSealed: Bool, maxPayload: Int)? in
            try s.book.requireUsable(); guard s.book.recordCount > 0 else { return nil }
            let sealed = s.book.headID < s.tailID
            return (s.book.headID, s.book.headOffset, sealed ? s.sealedHeadBytes : s.tailBytes, sealed, s.book.payloadBytes)
        }
        guard let step else { return nil }

        var headID = step.headID, headOffset = step.headOffset, stepLimit = step.limit, isSealed = step.isSealed
        var limit: UInt64 = 0, discoveredSealed: UInt64?, length: UInt64 = 0
        try withFailureLatch {
            while true {
                if let known = stepLimit { limit = known }
                else { try openReaderIfNeeded(headID); let sz = try Self.fileSize(fd: readerFD); limit = sz; discoveredSealed = sz }
                if headOffset == limit, isSealed {
                    let next = try stateLock.withLockUnchecked { s -> (UInt64, UInt64?, Bool) in
                        try s.book.requireUsable(); s.book.headID += 1; s.book.headOffset = 0; s.sealedHeadBytes = nil
                        let sealed = s.book.headID < s.tailID
                        return (s.book.headID, sealed ? s.sealedHeadBytes : s.tailBytes, sealed)
                    }
                    headID = next.0; headOffset = 0; stepLimit = next.1; isSealed = next.2; discoveredSealed = nil; continue
                }
                try openReaderIfNeeded(headID); break
            }
            length = try Self.preadCheckedLength(from: readerFD, at: headOffset, limit: limit, maxPayload: step.maxPayload)
        }

        let fd = readerFD, payloadOffset = headOffset + 8, payloadLength = Int(length)
        let result: Result<T, any Error>
        do {
            result = .success(try body(payloadLength) { buf, rel in
                do { try Self.preadFully(into: buf, from: fd, at: payloadOffset + UInt64(rel)) } catch { throw DiskIOError(underlying: error) }
            })
        } catch let io as DiskIOError { latchFailure(io.underlying); throw io.underlying }
        catch { result = .failure(error) }

        let nextOffset = headOffset + 8 + length
        let closeReader = try stateLock.withLockUnchecked { s -> Bool in
            try s.book.requireUsable()
            if let discoveredSealed, s.book.headID == headID, s.book.headID < s.tailID, s.sealedHeadBytes == nil { s.sealedHeadBytes = discoveredSealed }
            let currentLimit = s.book.headID == s.tailID ? s.tailBytes : (s.sealedHeadBytes ?? limit)
            s.book.commitPop(payloadBytes: payloadLength)
            if nextOffset == currentLimit, s.book.headID < s.tailID { s.book.headID += 1; s.book.headOffset = 0; s.sealedHeadBytes = nil; return true }
            s.book.headOffset = nextOffset; return false
        }
        if closeReader { Self.closeFD(&readerFD) }
        return try result.get()
    }

    func restore(to cursor: Cursor) throws {
        readLock.lock(); defer { readLock.unlock() }; trimLock.lock(); defer { trimLock.unlock() }
        let (tailAtStart, maxPayload) = try stateLock.withLockUnchecked { s -> (UInt64, Int) in
            try s.book.requireUsable(); try s.book.validate(cursor, chunkCount: s.chunkCount, tailID: s.tailID)
            return (s.tailID, s.book.writtenPayloadBytes - cursor.payloadPrefix)
        }
        try withFailureLatch {
            let fd = try Self.openReadOnly(chunkURL(cursor.chunkID))
            var adopted = false; defer { if !adopted { Darwin.close(fd) } }
            let size = try Self.fileSize(fd: fd)
            _ = try Self.preadCheckedLength(from: fd, at: cursor.offset, limit: size, maxPayload: maxPayload)
            try stateLock.withLockUnchecked { s in
                try s.book.requireUsable(); try s.book.validate(cursor, chunkCount: s.chunkCount, tailID: s.tailID)
                s.book.applyRestore(cursor); s.sealedHeadBytes = cursor.chunkID < tailAtStart ? size : nil
            }
            Self.closeFD(&readerFD); readerFD = fd; readerChunkID = cursor.chunkID; adopted = true
        }
    }

    func readHistory(from cursor: Cursor, visit: (Data) throws -> Bool) throws {
        let (lastChunk, lastChunkBytes) = try stateLock.withLockUnchecked { s -> (UInt64, UInt64) in
            try s.book.requireUsable(); try s.book.validate(cursor, chunkCount: s.chunkCount, tailID: s.tailID); return (s.tailID, s.tailBytes)
        }
        var chunkID = cursor.chunkID, offset = cursor.offset
        walk: while chunkID <= lastChunk {
            let fd = Darwin.open(chunkURL(chunkID).path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.invalidCursor }; defer { Darwin.close(fd) }
            let limit = chunkID == lastChunk ? lastChunkBytes : try Self.fileSize(fd: fd)
            while offset < limit {
                let len = try Self.preadCheckedLength(from: fd, at: offset, limit: limit, maxPayload: nil)
                let record = try Self.preadData(Int(len), from: fd, at: offset + 8)
                offset += 8 + len; if try !visit(record) { break walk }
            }
            chunkID += 1; offset = 0
        }
        guard stateLock.withLockUnchecked({ cursor.generation == $0.book.generation && !$0.book.isClosed }) else { throw Failure.invalidCursor }
    }

    func trimConsumed(toByteBudget budget: Int) throws {
        trimLock.lock(); defer { trimLock.unlock() }
        let target = max(0, budget)
        while let c = try stateLock.withLockUnchecked({ s -> (id: UInt64, maxBytes: Int)? in
            try s.book.requireUsable()
            guard s.diskBytes > target, s.book.oldestChunkID < s.book.headID, s.book.oldestChunkID < s.tailID else { return nil }
            return (s.book.oldestChunkID, s.diskBytes)
        }) {
            try withFailureLatch {
                let path = chunkURL(c.id).path; var info = stat()
                guard lstat(path, &info) == 0 else { throw Self.posixError() }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, UInt64(info.st_size) <= UInt64(c.maxBytes) else { throw Failure.corruptRecord }
                guard Darwin.unlink(path) == 0 else { throw Self.posixError() }
                let removed = Int(info.st_size)
                stateLock.withLockUnchecked { $0.diskBytes -= removed; $0.chunkCount -= 1; $0.book.oldestChunkID += 1 }
            }
        }
    }

    func reset() throws {
        try withExclusiveLocks {
            let (oldest, tail, chunks, pending) = try stateLock.withLockUnchecked { s -> (UInt64, UInt64, Int, UInt64?) in
                guard !s.book.isClosed else { throw Failure.closed }; return (s.book.oldestChunkID, s.tailID, s.chunkCount, s.pendingChunkID)
            }
            try withFailureLatch {
                Self.closeFD(&writerFD); Self.closeFD(&readerFD); deallocateReadScratch()
                if try restoreWhollyMissingDirectory() { stateLock.withLockUnchecked { $0.resetAll(); $0.book.failure = nil }; return }
                try verifyLeaseIdentity()
                if chunks > 0 { for id in oldest...tail { try removeChunkIfPresent(id) } }
                if let pending { try removeChunkIfPresent(pending) }
                stateLock.withLockUnchecked { $0.resetAll(); $0.book.failure = nil }
            }
        }
    }

    func close() throws {
        try withExclusiveLocks {
            Self.closeFD(&writerFD); Self.closeFD(&readerFD); deallocateReadScratch()
            var firstError: (any Error)?
            do { try FileManager.default.removeItem(at: storageDirectory) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {} catch { firstError = error }
            Self.closeFD(&leaseFD)
            stateLock.withLockUnchecked {
                $0.book.isClosed = true
                $0.resetAll()
                if let firstError { $0.book.failure = firstError }
            }
            if let firstError { throw firstError }
        }
    }

    static func sweepStaleSessionDirs(parentDirectory: URL, currentSession: String? = nil, now: Date = Date(),
                                      maxEntries: Int = 64, maxRemovals: Int = 8) -> StaleSweepResult {
        SessionDirectoryLiveness.sweepStale(
            base: parentDirectory, currentSession: currentSession, now: now, maxEntries: maxEntries, maxRemovals: maxRemovals,
            isCandidate: { $0.hasPrefix(directoryPrefix) && UUID(uuidString: String($0.dropFirst(directoryPrefix.count))) != nil },
            logPrefix: "[SoftwarePacketDiskFIFO]")
    }

    private static func scheduleStaleSweep(parentDirectory: URL, currentSession: String, throttleDefault: Bool) {
        if throttleDefault {
            let now = Date()
            guard lastDefaultSweep.withLockUnchecked({ if let prev = $0, now.timeIntervalSince(prev) < staleSweepInterval, now >= prev { return false }; $0 = now; return true }) else { return }
        }
        staleSweepQueue.async { _ = sweepStaleSessionDirs(parentDirectory: parentDirectory, currentSession: currentSession) }
    }
    private func withExclusiveLocks<T>(_ body: () throws -> T) rethrows -> T {
        writeLock.lock(); defer { writeLock.unlock() }; readLock.lock(); defer { readLock.unlock() }; trimLock.lock(); defer { trimLock.unlock() }; return try body()
    }
    private func withFailureLatch<T>(_ body: () throws -> T) throws -> T { do { return try body() } catch { latchFailure(error); throw error } }
    private func latchFailure(_ error: any Error) {
        guard (error as? Failure) != .invalidCursor else { return }
        stateLock.withLockUnchecked { if !$0.book.isClosed && $0.book.failure == nil { $0.book.failure = error } }
    }
    private func chunkURL(_ id: UInt64) -> URL { storageDirectory.appendingPathComponent("\(id).packets", isDirectory: false) }
    private static func closeFD(_ fd: inout Int32) { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private static func openReadOnly(_ url: URL) throws -> Int32 { let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC); guard fd >= 0 else { throw posixError() }; return fd }
    private func openReaderIfNeeded(_ id: UInt64) throws {
        if readerFD >= 0, readerChunkID == id { return }
        Self.closeFD(&readerFD); readerFD = try Self.openReadOnly(chunkURL(id)); readerChunkID = id
    }
    private func ensureReadScratch(capacity: Int) -> UnsafeMutableRawBufferPointer {
        if readScratch.count < capacity {
            deallocateReadScratch()
            readScratch = .allocate(byteCount: capacity <= Self.maxRetainedScratchBytes ? max(64 << 10, capacity) : capacity, alignment: 16)
        }
        return readScratch
    }
    private func deallocateReadScratch() { if readScratch.baseAddress != nil { readScratch.deallocate(); readScratch = .init(start: nil, count: 0) } }
    private static func fileSize(fd: Int32) throws -> UInt64 { var st = stat(); guard fstat(fd, &st) == 0, st.st_size >= 0 else { throw posixError() }; return UInt64(st.st_size) }
    private static func preadCheckedLength(from fd: Int32, at offset: UInt64, limit: UInt64, maxPayload: Int?) throws -> UInt64 {
        guard offset <= limit, limit - offset >= 8 else { throw Failure.corruptRecord }
        var big: UInt64 = 0; try withUnsafeMutableBytes(of: &big) { try preadFully(into: $0, from: fd, at: offset) }
        let len = UInt64(bigEndian: big)
        guard len <= limit - offset - 8, maxPayload.map({ len <= UInt64($0) }) ?? true else { throw Failure.corruptRecord }
        return len
    }
    private static func preadData(_ len: Int, from fd: Int32, at offset: UInt64) throws -> Data {
        guard len > 0 else { return Data() }
        var data = Data(count: len); try data.withUnsafeMutableBytes { try preadFully(into: $0, from: fd, at: offset) }; return data
    }
    private static func preadFully(into buffer: UnsafeMutableRawBufferPointer, from fd: Int32, at offset: UInt64) throws {
        guard buffer.count > 0, let base = buffer.baseAddress else { return }
        guard offset <= UInt64(Int64.max) - UInt64(buffer.count) else { throw Failure.corruptRecord }
        var done = 0
        while done < buffer.count {
            let n = Darwin.pread(fd, base + done, buffer.count - done, off_t(offset + UInt64(done)))
            if n > 0 { done += n; continue }; if n < 0, errno == EINTR { continue }; if n < 0 { throw posixError() }; throw Failure.corruptRecord
        }
    }
    private static func writeParts(_ p0: UnsafeRawBufferPointer, _ p1: UnsafeRawBufferPointer,
                                   _ p2: UnsafeRawBufferPointer, _ p3: UnsafeRawBufferPointer, totalBodyBytes: Int, to fd: Int32) throws {
        var lengthBE = UInt64(totalBodyBytes).bigEndian
        try withUnsafeBytes(of: &lengthBE) { head in
            try withUnsafeTemporaryAllocation(of: iovec.self, capacity: 5) { vec in
                var count = 0
                func add(_ b: UnsafeRawBufferPointer) { guard b.count > 0, let base = b.baseAddress else { return }; vec[count] = iovec(iov_base: UnsafeMutableRawPointer(mutating: base), iov_len: b.count); count += 1 }
                add(head); add(p0); add(p1); add(p2); add(p3)
                var idx = 0
                while idx < count {
                    let n = Darwin.writev(fd, vec.baseAddress! + idx, Int32(count - idx))
                    if n > 0 {
                        var rem = n; while idx < count, rem >= vec[idx].iov_len { rem -= vec[idx].iov_len; idx += 1 }
                        if idx < count, rem > 0 { vec[idx].iov_base = vec[idx].iov_base!.advanced(by: rem); vec[idx].iov_len -= rem }
                        continue
                    }
                    if n < 0, errno == EINTR { continue }; if n < 0 { throw posixError() }; throw Failure.capacityExceeded
                }
            }
        }
    }
    private func removeChunkIfPresent(_ id: UInt64) throws {
        let path = chunkURL(id).path; var info = stat()
        guard lstat(path, &info) == 0 else { if errno == ENOENT { return }; throw Self.posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.corruptRecord }
        guard Darwin.unlink(path) == 0 || errno == ENOENT else { throw Self.posixError() }
    }
    private func verifyLeaseIdentity() throws {
        var held = stat(), named = stat()
        let marker = storageDirectory.appendingPathComponent(SessionDirectoryLiveness.markerName).path
        guard leaseFD >= 0, fstat(leaseFD, &held) == 0, lstat(marker, &named) == 0,
              named.st_mode & S_IFMT == S_IFREG, held.st_dev == named.st_dev, held.st_ino == named.st_ino else { throw Failure.sessionLeaseLost }
    }
    private func restoreWhollyMissingDirectory() throws -> Bool {
        var info = stat()
        if lstat(storageDirectory.path, &info) == 0 { guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.sessionLeaseLost }; return false }
        guard errno == ENOENT else { throw Self.posixError() }; guard mkdir(storageDirectory.path, 0o700) == 0 else { throw Self.posixError() }
        do { let r = try SessionDirectoryLiveness.acquireExclusive(sessionDir: storageDirectory); Self.closeFD(&leaseFD); leaseFD = r }
        catch { try? FileManager.default.removeItem(at: storageDirectory); throw error }
        return true
    }
}
