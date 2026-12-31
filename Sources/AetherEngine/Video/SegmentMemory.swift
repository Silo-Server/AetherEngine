import Darwin
import Foundation
import os

/// How much of a session's video may be held in memory (`LoadOptions.segmentMemoryLimits`).
public struct SegmentMemoryLimits: Sendable, Equatable {
    /// Media from the picture on screen onward, the segment being written included. The source is not read further
    /// while this much is held.
    public var aheadBytes: Int
    /// Media already played, or left behind by a seek. The system may take it back at any time.
    public var playedBytes: Int
    /// How many seconds past the picture `aheadBytes` has to hold everywhere in the title, for example the host's
    /// skip length. A title with a busier stretch than that uses files.
    public var minimumAheadSeconds: Double

    /// Far more than any device has to spare, and small enough to add up.
    private static let mostBytes = 1 << 36

    public init(aheadBytes: Int, playedBytes: Int, minimumAheadSeconds: Double = 0) {
        self.aheadBytes = min(max(1, aheadBytes), Self.mostBytes); self.playedBytes = min(max(0, playedBytes), Self.mostBytes)
        self.minimumAheadSeconds = minimumAheadSeconds.isFinite ? max(0, minimumAheadSeconds) : 0
    }
}

/// One segment's bytes in a single region: appended by the producer, read while it grows, reclaimable once played.
///
/// The region is reserved as large as the session's whole limit, and only touched pages count, so a segment grows
/// without being copied. `seal()` gives the unused end back. A segment that would need more fails, which ends
/// playback with an error instead of the system ending the app.
final class SegmentBuffer: @unchecked Sendable {
    private struct State {
        var count = 0, regionBytes: Int, leases = 0
        var isSealed = false, wantsReclaimable = false, isVolatile = false, wasReclaimed = false
    }

    private let base: UnsafeMutableRawPointer, held: OSAllocatedUnfairLock<Int>
    private let state: OSAllocatedUnfairLock<State>

    init?(reservedBytes: Int, held: OSAllocatedUnfairLock<Int>) {
        let page = Int(getpagesize()), region = max(page, (reservedBytes + page - 1) / page * page)
        var address: vm_address_t = 0
        guard vm_allocate(mach_task_self_, &address, vm_size_t(region), VM_FLAGS_ANYWHERE | VM_FLAGS_PURGABLE) == KERN_SUCCESS,
              let base = UnsafeMutableRawPointer(bitPattern: UInt(address)) else { return nil }
        self.base = base; self.held = held; self.state = OSAllocatedUnfairLock(initialState: State(regionBytes: region))
    }

    deinit {
        let last = state.withLock { $0 }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: base)), vm_size_t(last.regionBytes))
        held.withLock { $0 -= last.count }
    }

    var count: Int { state.withLock { $0.count } }

    /// Only the producer appends, so the copy needs no lock. Readers see the bytes once `count` covers them.
    func append(_ bytes: UnsafeRawPointer, count added: Int) -> Bool {
        let start = state.withLock { $0.isSealed || added > $0.regionBytes - $0.count ? nil : $0.count }
        guard let start else { return false }
        memcpy(base + start, bytes, added)
        held.withLock { $0 += added }
        state.withLock { $0.count += added }
        return true
    }

    /// Before any reader exists.
    func reset() {
        let dropped = state.withLock { s -> Int in defer { s.count = 0 }; return s.count }
        held.withLock { $0 -= dropped }
    }

    func seal() {
        state.withLock { s in
            guard !s.isSealed else { return }
            s.isSealed = true
            let page = Int(getpagesize()), used = max(page, (s.count + page - 1) / page * page)
            guard used < s.regionBytes else { return }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: base + used)), vm_size_t(s.regionBytes - used))
            s.regionBytes = used
        }
    }

    /// Bytes from `offset`, without a copy. The buffer stays, and is not reclaimed, until the data is released. Nil
    /// when there are none, or when the system has taken them.
    func read(from offset: Int = 0, maxBytes: Int = .max) -> Data? {
        let length = state.withLock { s -> Int in
            guard s.count > offset, makeNonvolatile(&s) else { return 0 }
            s.leases += 1
            return min(maxBytes, s.count - offset)
        }
        guard length > 0 else { return nil }
        return Data(bytesNoCopy: base + offset, count: length, deallocator: .custom { _, _ in self.endLease() })
    }

    /// Keeps the bytes for a reader that comes back for more. False when they are already gone.
    func pin() -> Bool { state.withLock { s in guard makeNonvolatile(&s) else { return false }; s.leases += 1; return true } }
    func unpin() { endLease() }
    var isBeingRead: Bool { state.withLock { $0.leases > 0 } }

    private func endLease() { state.withLock { s in s.leases -= 1; makeVolatileIfUnused(&s) } }

    /// Lets the system take a sealed buffer back, or holds on to it again. False when it is already gone.
    @discardableResult
    func setReclaimable(_ reclaimable: Bool) -> Bool {
        state.withLock { s in
            s.wantsReclaimable = reclaimable
            guard reclaimable else { return makeNonvolatile(&s) }
            makeVolatileIfUnused(&s)
            return !s.wasReclaimed
        }
    }

    var isIntact: Bool {
        state.withLock { s in
            if s.isVolatile, !s.wasReclaimed {
                var purgeable: Int32 = 0
                s.wasReclaimed = control(1, &purgeable) && purgeable == VM_PURGABLE_EMPTY
            }
            return !s.wasReclaimed
        }
    }

    private func makeVolatileIfUnused(_ s: inout State) {
        guard s.wantsReclaimable, s.isSealed, s.leases == 0, !s.isVolatile, !s.wasReclaimed else { return }
        var purgeable = VM_PURGABLE_VOLATILE
        s.isVolatile = control(0, &purgeable)
    }

    private func makeNonvolatile(_ s: inout State) -> Bool {
        guard s.isVolatile else { return !s.wasReclaimed }
        var purgeable = VM_PURGABLE_NONVOLATILE
        s.isVolatile = false
        s.wasReclaimed = !control(0, &purgeable) || purgeable == VM_PURGABLE_EMPTY
        return !s.wasReclaimed
    }

    /// `operation`: 0 sets the state and returns the old one, 1 reads it (`VM_PURGABLE_SET_STATE`, `_GET_STATE`).
    private func control(_ operation: vm_purgable_t, _ purgeable: inout Int32) -> Bool {
        vm_purgable_control(mach_task_self_, vm_address_t(UInt(bitPattern: base)), operation, &purgeable) == KERN_SUCCESS
    }

    func reclaimForTesting() {
        state.withLock { s in
            guard s.isVolatile else { return }
            var purgeable = VM_PURGABLE_EMPTY
            _ = control(0, &purgeable)
        }
    }
}

/// The segments of a session that keeps them in memory, by the name their file would have.
///
/// `SegmentCache` goes on working with names, so its rules about what is stored hold for both. A buffer the system
/// has taken back counts as a file that vanished.
final class SegmentMemoryStore: @unchecked Sendable {
    let limits: SegmentMemoryLimits
    private let buffers = OSAllocatedUnfairLock(initialState: [URL: SegmentBuffer]())
    private let held = OSAllocatedUnfairLock(initialState: 0)

    /// A host may have set the fields one by one, so the bounds of the initializer apply here again.
    init(limits: SegmentMemoryLimits) {
        self.limits = SegmentMemoryLimits(aheadBytes: limits.aheadBytes, playedBytes: limits.playedBytes, minimumAheadSeconds: limits.minimumAheadSeconds)
    }

    /// Everything not yet released: stored, being written, and evicted while somebody still reads it.
    var heldBytes: Int { held.withLock { $0 } }

    func create(_ name: URL) -> SegmentBuffer? {
        guard let buffer = SegmentBuffer(reservedBytes: limits.aheadBytes + limits.playedBytes, held: held) else { return nil }
        buffers.withLock { $0[name] = buffer }
        return buffer
    }
    func buffer(_ name: URL) -> SegmentBuffer? { buffers.withLock { $0[name] } }
    func move(_ name: URL, to target: URL) -> Bool {
        buffers.withLock { b in
            guard let buffer = b.removeValue(forKey: name) else { return false }
            b[target] = buffer; return true
        }
    }
    /// The buffer is released outside the lock: its memory goes back to the system there.
    func remove(_ name: URL) { let removed = buffers.withLock { $0.removeValue(forKey: name) }; _ = removed }
    func removeAll() { let removed = buffers.withLock { b in defer { b = [:] }; return b }; _ = removed }
}
