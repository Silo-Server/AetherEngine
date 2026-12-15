import Darwin
import Foundation
import os

/// Software VOD packet store in purgeable VM chunks (tvOS default). Consumed chunks become volatile
/// history reclaimable under memory pressure; unread chunks remain non-volatile.
final class SoftwarePacketMemoryFIFO: @unchecked Sendable {
    private final class Chunk {
        private static let setState: vm_purgable_t = 0, getState: vm_purgable_t = 1
        let id: UInt64, base: UnsafeMutableRawPointer, capacity: Int, kernelMayPurge: Bool
        var used = 0; private(set) var isVolatile = false

        init(id: UInt64, capacity: Int, kernelMayPurge: Bool) throws {
            var addr: vm_address_t = 0
            let kr = vm_allocate(mach_task_self_, &addr, vm_size_t(capacity), VM_FLAGS_ANYWHERE | VM_FLAGS_PURGABLE)
            guard kr == KERN_SUCCESS, let base = UnsafeMutableRawPointer(bitPattern: UInt(addr)) else {
                throw SoftwarePacketDiskFIFO.Failure.capacityExceeded
            }
            self.id = id; self.base = base; self.capacity = capacity; self.kernelMayPurge = kernelMayPurge
        }
        deinit { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: base)), vm_size_t(capacity)) }

        @discardableResult func setVolatile(_ volatile: Bool) -> Bool {
            guard volatile != isVolatile else { return true }
            if volatile, !kernelMayPurge { isVolatile = true; return true }
            var state: Int32 = volatile ? VM_PURGABLE_VOLATILE : VM_PURGABLE_NONVOLATILE
            let kr = vm_purgable_control(mach_task_self_, vm_address_t(UInt(bitPattern: base)), Self.setState, &state)
            if volatile { if kr == KERN_SUCCESS { isVolatile = true }; return true }
            isVolatile = false; return kr == KERN_SUCCESS && state != VM_PURGABLE_EMPTY
        }
        var isEmptied: Bool {
            guard isVolatile else { return false }; var state: Int32 = 0
            return vm_purgable_control(mach_task_self_, vm_address_t(UInt(bitPattern: base)), Self.getState, &state) == KERN_SUCCESS && state == VM_PURGABLE_EMPTY
        }
        func purgeForTesting() { var s: Int32 = VM_PURGABLE_EMPTY; vm_purgable_control(mach_task_self_, vm_address_t(UInt(bitPattern: base)), Self.setState, &s) }
        func readLength(at offset: Int) -> UInt64 { UInt64(littleEndian: UnsafeRawPointer(base.advanced(by: offset)).loadUnaligned(as: UInt64.self)) }
    }

    private struct State: @unchecked Sendable {
        var book = SoftwarePacketFIFOBookkeeping(), chunks: [Chunk] = [], purgedChunks = 0
        var tailID: UInt64 { chunks.last?.id ?? book.oldestChunkID }
        var nonVolatileBytes: Int { chunks.reduce(0) { $0 + ($1.isVolatile ? 0 : $1.used) } }
        mutating func fail(_ error: SoftwarePacketDiskFIFO.Failure) -> SoftwarePacketDiskFIFO.Failure { book.failure = error; return error }
        mutating func chunk(_ id: UInt64) throws -> Chunk {
            guard id >= book.oldestChunkID, Int(id - book.oldestChunkID) < chunks.count else { throw fail(.corruptRecord) }
            return chunks[Int(id - book.oldestChunkID)]
        }
        mutating func evictPurged(through id: UInt64) {
            while let oldest = chunks.first, oldest.id <= id, oldest.id < book.headID {
                chunks.removeFirst(); book.oldestChunkID = oldest.id + 1; purgedChunks += 1
            }
        }
        mutating func reclaim(from first: UInt64, through last: UInt64) throws {
            var newestPurged: UInt64?, id = first
            while id <= last { if !(try chunk(id).setVolatile(false)) { newestPurged = id }; id += 1 }
            guard let newestPurged else { return }
            evictPurged(through: newestPurged)
            for c in chunks where c.id < book.headID { c.setVolatile(true) }
            throw SoftwarePacketDiskFIFO.Failure.invalidCursor
        }
    }

    private let chunkTargetBytes: Int, historyCapBytes: Int, kernelMayPurge: Bool
    var retainsConsumedPackets: Bool { historyCapBytes > 0 }
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    var purgedChunks: Int { stateLock.withLockUnchecked { $0.purgedChunks } }

    init(chunkTargetBytes: Int = 4 << 20, historyCapBytes: Int, kernelMayPurge: Bool = true) {
        let page = Int(getpagesize())
        self.chunkTargetBytes = max(page, (chunkTargetBytes + page - 1) / page * page)
        self.historyCapBytes = max(0, historyCapBytes); self.kernelMayPurge = kernelMayPurge
    }

    var snapshot: SoftwarePacketDiskFIFO.Snapshot { stateLock.withLockUnchecked { $0.book.snapshot(diskByteCount: $0.nonVolatileBytes, chunkCount: $0.chunks.count) } }

    @discardableResult func append(_ data: Data) throws -> SoftwarePacketDiskFIFO.Cursor {
        try appendRecord(byteCount: data.count) { target in data.withUnsafeBytes { if let src = $0.baseAddress { target.copyMemory(from: src, byteCount: data.count) } } }
    }
    @discardableResult func append(encoding packet: SoftwareStoredPacket) throws -> SoftwarePacketDiskFIFO.Cursor {
        try appendRecord(byteCount: packet.encodedByteCount) { packet.encode(into: $0) }
    }

    private func appendRecord(byteCount: Int, write: (UnsafeMutableRawPointer) -> Void) throws -> SoftwarePacketDiskFIFO.Cursor {
        try stateLock.withLockUnchecked { s in
            try s.book.requireUsable()
            let recordBytes = try SoftwarePacketFIFOBookkeeping.checkedSum(byteCount, 8)
            try s.book.validateAppendCapacity(payloadBytes: byteCount)
            do {
                if s.chunks.isEmpty || s.chunks[s.chunks.count - 1].capacity - s.chunks[s.chunks.count - 1].used < recordBytes {
                    let page = Int(getpagesize()), capacity = max(chunkTargetBytes, (recordBytes + page - 1) / page * page)
                    let id = s.chunks.isEmpty ? s.book.oldestChunkID : s.chunks[s.chunks.count - 1].id + 1
                    if s.chunks.isEmpty { s.book.headID = id; s.book.headOffset = 0 }
                    s.chunks.append(try Chunk(id: id, capacity: capacity, kernelMayPurge: kernelMayPurge))
                }
            } catch { s.book.failure = error; throw error }
            let tail = s.chunks[s.chunks.count - 1], cursor = s.book.makeCursor(chunkID: tail.id, offset: UInt64(tail.used))
            var length = UInt64(byteCount).littleEndian
            withUnsafeBytes(of: &length) { tail.base.advanced(by: tail.used).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            write(tail.base.advanced(by: tail.used + 8))
            tail.used += recordBytes; s.book.commitAppend(payloadBytes: byteCount)
            return cursor
        }
    }

    func pop() throws -> Data? { try popRecord { Data($0) } }

    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? {
        try stateLock.withLockUnchecked { s in
            try s.book.requireUsable(); guard s.book.recordCount > 0 else { return nil }
            var head = try s.chunk(s.book.headID), offset = Int(s.book.headOffset)
            if offset == head.used, s.book.headID < s.tailID {
                head.setVolatile(true); s.book.headID += 1; s.book.headOffset = 0; offset = 0; head = try s.chunk(s.book.headID)
            }
            guard head.used - offset >= 8 else { throw s.fail(.corruptRecord) }
            let length = head.readLength(at: offset)
            guard length <= UInt64(s.book.payloadBytes), Int(length) <= head.used - offset - 8 else { throw s.fail(.corruptRecord) }
            let result = Result { try body(UnsafeRawBufferPointer(start: head.base.advanced(by: offset + 8), count: Int(length))) }
            offset += 8 + Int(length); s.book.headOffset = UInt64(offset); s.book.commitPop(payloadBytes: Int(length))
            if offset == head.used, s.book.headID < s.tailID { head.setVolatile(true); s.book.headID += 1; s.book.headOffset = 0 }
            return try result.get()
        }
    }

    func restore(to cursor: SoftwarePacketDiskFIFO.Cursor) throws {
        try stateLock.withLockUnchecked { s in
            try s.book.requireUsable(); try s.book.validate(cursor, chunkCount: s.chunks.count, tailID: s.tailID)
            guard Int(cursor.offset) + 8 <= (try s.chunk(cursor.chunkID)).used else { throw SoftwarePacketDiskFIFO.Failure.invalidCursor }
            if cursor.chunkID < s.book.headID { try s.reclaim(from: cursor.chunkID, through: s.book.headID - 1) }
            else { var id = s.book.headID; while id < cursor.chunkID { try s.chunk(id).setVolatile(true); id += 1 } }
            s.book.applyRestore(cursor)
        }
    }

    func readHistory(from cursor: SoftwarePacketDiskFIFO.Cursor, visit: (Data) throws -> Bool) throws {
        let walkGen = try stateLock.withLockUnchecked { s -> UUID in
            try s.book.requireUsable(); try s.book.validate(cursor, chunkCount: s.chunks.count, tailID: s.tailID); return s.book.generation
        }
        var id = cursor.chunkID, offset = Int(cursor.offset)
        walk: while true {
            let (records, isLast) = try stateLock.withLockUnchecked { s -> ([Data], Bool) in
                guard s.book.generation == walkGen, !s.book.isClosed, id >= s.book.oldestChunkID, id <= s.tailID else {
                    throw SoftwarePacketDiskFIFO.Failure.invalidCursor
                }
                let chunk = try s.chunk(id), wasVolatile = chunk.isVolatile
                if wasVolatile, !chunk.setVolatile(false) { s.evictPurged(through: id); throw SoftwarePacketDiskFIFO.Failure.invalidCursor }
                var localOffset = offset, out: [Data] = []
                while chunk.used - localOffset >= 8 {
                    let length = chunk.readLength(at: localOffset)
                    guard Int(length) <= chunk.used - localOffset - 8 else { throw SoftwarePacketDiskFIFO.Failure.corruptRecord }
                    out.append(Data(bytes: chunk.base.advanced(by: localOffset + 8), count: Int(length))); localOffset += 8 + Int(length)
                }
                if wasVolatile, id < s.book.headID { chunk.setVolatile(true) }
                return (out, id == s.tailID)
            }
            for record in records where try !visit(record) { break walk }
            if isLast { break }; id += 1; offset = 0
        }
        guard stateLock.withLockUnchecked({ $0.book.generation == walkGen && !$0.book.isClosed }) else { throw SoftwarePacketDiskFIFO.Failure.invalidCursor }
    }

    func trimConsumed(toByteBudget budget: Int) throws {
        try stateLock.withLockUnchecked { s in
            try s.book.requireUsable()
            var history = s.chunks.reduce(0) { $0 + ($1.id < s.book.headID ? $1.used : 0) }
            while history > historyCapBytes, let oldest = s.chunks.first, oldest.id < s.book.headID {
                s.chunks.removeFirst(); s.book.oldestChunkID = oldest.id + 1; history -= oldest.used
            }
        }
    }
    func evictPurgedHistory() -> Bool {
        stateLock.withLockUnchecked { s in
            guard let newest = s.chunks.last(where: { $0.id < s.book.headID && $0.isEmptied })?.id else { return false }
            s.evictPurged(through: newest); return true
        }
    }
    func purgeHistoryForTesting() { stateLock.withLockUnchecked { for c in $0.chunks where c.isVolatile { c.purgeForTesting() } } }
    func reset() throws {
        try stateLock.withLockUnchecked { s in
            guard !s.book.isClosed else { throw SoftwarePacketDiskFIFO.Failure.closed }
            s.chunks.removeAll(); s.book.resetCounters(); s.book.failure = nil
        }
    }
    func close() throws { stateLock.withLockUnchecked { $0.book.isClosed = true; $0.chunks.removeAll() } }
}

extension SoftwarePacketMemoryFIFO: SoftwarePacketStore {}
