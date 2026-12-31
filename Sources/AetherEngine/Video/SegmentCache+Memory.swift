import Foundation
import os

/// The rules of a session that keeps its segments in memory.
///
/// Two kinds of segment, both counted in bytes. What lies between the picture and the producer is **firm**: it is
/// never evicted to make room, and the producer waits once it reaches the limit ahead. Everything else was played or
/// was left behind by a seek: the nearest is kept up to the limit for played media, and the system may take it back.
extension SegmentCache {
    struct MemoryState {
        /// Asked outside the lock. The segment on screen, or the one a seek is on its way to.
        var pictureIndexProvider: (@Sendable () -> Int?)?
        var picture: Int?
        /// Whether media ahead may be dropped on a warning too: playback stands still, so it would not play out, and
        /// the source is there to load it again.
        var mayShedOnWarningProvider: (@Sendable () -> Bool)?
        /// The segment the producer writes.
        var head = -1
        /// The first segment dropped ahead of the picture. The producer stays put until it is asked for again.
        var shedFrom: Int?
        var pressure: Pressure?, pressureUntil = DispatchTime(uptimeNanoseconds: 0)
        var pressureSource: DispatchSourceMemoryPressure?, checkTimer: DispatchSourceTimer?
        var availableBytes: @Sendable () -> Int? = { SegmentCache.processMemoryAvailable() }
    }

    enum Pressure: Sendable { case warning, critical }

    static let pressureHoldSeconds: Double = 60
    /// What the process keeps for everything but video. Below it the buffer shrinks. A first value, to be measured on
    /// a device with the host's controls open.
    static let memoryReserveBytes = 128 << 20

    /// What the process may still allocate before the system ends it. Nil on macOS, which has no such limit.
    static func processMemoryAvailable() -> Int? {
        #if os(macOS) || targetEnvironment(simulator)
        return nil
        #else
        return Int(os_proc_available_memory())
        #endif
    }

    func startWatchingMemoryPressure() {
        guard memory != nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.noteMemoryPressure(source.data.contains(.critical) ? .critical : .warning)
        }
        // The producer checks before each packet, but it may be parked for another reason, or done.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.reconcileMemory() }
        withCondition { memoryState.pressureSource = source; memoryState.checkTimer = timer }
        source.resume(); timer.resume()
    }

    /// Lets go of what was played since, and of more where the process has little memory left.
    func reconcileMemory() {
        let picture = memoryState.pictureIndexProvider?(), maySheds = memoryState.mayShedOnWarningProvider?() == true
        let dropped = withCondition { () -> [URL] in
            guard !isClosedLocked else { return [] }
            memoryState.picture = picture
            var dropped = pruneMemoryLocked()
            if maySheds, memoryIsShortLocked { dropped += shedAheadLocked(isShort: true) }
            if !dropped.isEmpty { signalLocked() }
            return dropped
        }
        discard(dropped)
        if !dropped.isEmpty { residentSetChanged() }
    }

    /// Gives the memory back when the session stops. Closing waits for the producer and the readers, and the next
    /// title may load meanwhile. A reader keeps what it is reading.
    func releaseMemory() {
        guard let memory else { return }
        _ = withCondition { removeLocked(Array(entries.keys)) }
        memory.removeAll()
    }

    /// Played media goes at once. A warning halves what may be read ahead. What is there plays out in half a minute,
    /// and after a lost source nothing could replace it, so only a paused session drops the far end. A critical
    /// warning always does.
    func noteMemoryPressure(_ level: Pressure) {
        guard memory != nil else { return }
        let picture = memoryState.pictureIndexProvider?(), sheds = level == .critical || memoryState.mayShedOnWarningProvider?() == true
        let (dropped, held) = withCondition { () -> ([URL], Int) in
            guard !isClosedLocked else { return ([], 0) }
            memoryState.picture = picture
            if memoryState.pressure != .critical || !underPressureLocked { memoryState.pressure = level }
            memoryState.pressureUntil = .now() + Self.pressureHoldSeconds
            var dropped = pruneMemoryLocked()
            if sheds { dropped += shedAheadLocked(isShort: false) }
            signalLocked()
            return (dropped, memory?.heldBytes ?? 0)
        }
        discard(dropped)
        if !dropped.isEmpty { residentSetChanged() }
        EngineLog.emitLazy("[SegmentCache] memory pressure (\(level)): dropped \(dropped.count) segment(s) of \(held >> 20) MiB held", category: .session)
    }

    private var underPressureLocked: Bool { memoryState.pressure != nil && DispatchTime.now() < memoryState.pressureUntil }
    private var memoryIsShortLocked: Bool { memoryState.availableBytes().map { $0 < Self.memoryReserveBytes } ?? false }

    /// - Parameter isShort: Whether the process is close to its own limit.
    private func aheadLimitLocked(isShort: Bool) -> Int {
        guard let limit = memory?.limits.aheadBytes else { return .max }
        if isShort { return limit / 4 }
        guard underPressureLocked else { return limit }
        return memoryState.pressure == .critical ? limit / 4 : limit / 2
    }

    /// The picture, or AVPlayer's last request where that is earlier, as right after a seek back.
    private var firmStartLocked: Int { min(currentTargetIndex, memoryState.picture ?? currentTargetIndex) }

    /// The last firm index: everything below the producer, and a run stored before it that continues there.
    private func firmEndLocked(from start: Int) -> Int {
        var end = max(start, memoryState.head)
        while entries[end] != nil || (foldCounts[end] ?? 0) > 0 { end += 1 }
        return end - 1
    }

    private func firmBytesLocked(from start: Int, through end: Int) -> Int {
        entryBytes.reduce(0) { $0 + ($1.key >= start && $1.key <= end ? $1.value : 0) }
    }

    /// Drops what the limit for played media does not cover, and lets the system reclaim the rest of it.
    /// - Parameter keepingFetched: False gives up the segments AVPlayer has fetched but not shown yet.
    func pruneMemoryLocked(keepingFetched: Bool = true) -> [URL] {
        guard let memory else { return [] }
        let start = keepingFetched ? firmStartLocked : currentTargetIndex, end = firmEndLocked(from: start)
        var gone: [Int] = [], extras: [Int] = []
        for (index, name) in entries {
            if index < start || index > end { extras.append(index) }
            else if memory.buffer(name)?.setReclaimable(false) != true { gone.append(index) }
        }
        extras.sort { abs($0 - start) < abs($1 - start) }
        var room = !keepingFetched || underPressureLocked || memoryIsShortLocked ? 0 : memory.limits.playedBytes
        for index in extras {
            let bytes = entryBytes[index] ?? 0
            if bytes <= room, let name = entries[index], memory.buffer(name)?.setReclaimable(true) == true { room -= bytes }
            else { room = 0; gone.append(index) }
        }
        return removeLocked(gone)
    }

    private func shedAheadLocked(isShort: Bool) -> [URL] {
        let start = firmStartLocked, end = firmEndLocked(from: start)
        var bytes = firmBytesLocked(from: start, through: end), gone: [Int] = []
        let limit = aheadLimitLocked(isShort: isShort)
        // The segment AVPlayer reads and the one after it stay.
        for index in entries.keys.filter({ $0 > currentTargetIndex + 1 && $0 >= start && $0 <= end }).sorted(by: >) {
            guard bytes > limit else { break }
            bytes -= entryBytes[index] ?? 0; gone.append(index)
        }
        if let first = gone.last { memoryState.shedFrom = min(first, memoryState.shedFrom ?? first) }
        return removeLocked(gone)
    }

    private func removeLocked(_ indices: [Int]) -> [URL] {
        let names = indices.compactMap { removeEntryLocked($0)?.0 }
        noteEvictionsLocked(names.count)
        return names
    }

    /// Drops entries whose memory the system has taken back, so that they read as gaps.
    func dropReclaimedLocked() {
        guard let memory else { return }
        let gone = entries.filter { memory.buffer($0.value)?.isIntact != true }.map(\.key)
        for name in removeLocked(gone) { memory.remove(name) }
    }

    /// Whether the producer has to wait before it reads on for segment `head`. Never while AVPlayer waits for that
    /// segment: it would stop. That is also so while it reads the segment as it is written and has since asked for an
    /// earlier one. AVPlayer can ask for one segment after another while the picture stands still, so from the total
    /// limit on, what it has already fetched makes room.
    func memoryIsFull(head: Int) -> Bool {
        guard let memory else { return false }
        let picture = memoryState.pictureIndexProvider?()
        let (isFull, dropped) = withCondition { () -> (Bool, [URL]) in
            let moved = memoryState.head != head || memoryState.picture != picture
            memoryState.head = head; memoryState.picture = picture
            if let shed = memoryState.shedFrom, head <= shed { memoryState.shedFrom = nil }
            let isShort = memoryIsShortLocked
            var dropped = moved ? pruneMemoryLocked() : []
            let isWanted = currentTargetIndex >= head
            if isWanted { memoryState.shedFrom = nil }   // AVPlayer went past the gap.
            if isWanted || inProgress[head].flatMap({ memory.buffer($0) })?.isBeingRead == true {
                if memory.heldBytes >= memory.limits.aheadBytes + memory.limits.playedBytes { dropped += pruneMemoryLocked(keepingFetched: false) }
                return (false, dropped)
            }
            if memoryState.shedFrom != nil { return (true, dropped) }
            let start = firmStartLocked
            // Being written, or evicted and still read by somebody.
            let unstored = memory.heldBytes - totalBytesLocked - dropped.reduce(0) { $0 + (memory.buffer($1)?.count ?? 0) }
            let ahead = firmBytesLocked(from: start, through: firmEndLocked(from: start)) + max(0, unstored)
            return (ahead >= aheadLimitLocked(isShort: isShort), dropped)
        }
        discard(dropped)
        if !dropped.isEmpty { residentSetChanged() }
        return isFull
    }
}
