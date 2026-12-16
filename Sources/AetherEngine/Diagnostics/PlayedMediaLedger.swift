import Foundation
import os

/// AE#514: played media bytes keyed by exact source-axis PTS in head-indexed power-of-2 rings
/// so front consumption is O(1) while preserving exact `(pts, bytes)` semantics.
final class PlayedMediaLedger: Sendable {
    enum Track: Int, CaseIterable { case video = 0, audio = 1 }
    private struct Entry: Sendable { var pts: Double; var bytes: Int }

    private struct TrackRing: Sendable {
        private var storage: [Entry] = []
        private var head = 0
        private(set) var count = 0
        @inline(__always) private var mask: Int { storage.count - 1 }
        var lastPTS: Double? { count > 0 ? storage[(head + count - 1) & mask].pts : nil }

        @inline(__always)
        subscript(_ i: Int) -> Entry {
            get { storage[(head + i) & mask] }
            set { storage[(head + i) & mask] = newValue }
        }

        func lowerBound(_ pts: Double) -> Int {
            var low = 0, high = count
            while low < high {
                let mid = (low + high) >> 1
                if storage[(head + mid) & mask].pts < pts { low = mid + 1 } else { high = mid }
            }
            return low
        }

        mutating func dropFirst(_ n: Int) {
            guard n > 0 else { return }
            if n >= count { head = 0; count = 0 } else { head = (head + n) & mask; count -= n }
        }

        mutating func truncate(to newCount: Int) {
            if newCount <= 0 { head = 0; count = 0 } else if newCount < count { count = newCount }
        }

        mutating func insert(_ entry: Entry, at index: Int) {
            if count == storage.count {
                let newCap = max(64, storage.count * 2)
                var next = [Entry](repeating: Entry(pts: 0, bytes: 0), count: newCap)
                if count > 0 { let m = mask; for i in 0..<count { next[i] = storage[(head + i) & m] } }
                storage = next; head = 0
            }
            let m = mask; var i = count
            while i > index { storage[(head + i) & m] = storage[(head + i - 1) & m]; i -= 1 }
            storage[(head + index) & m] = entry; count += 1
        }
    }

    private struct State: Sendable { var video = TrackRing(), audio = TrackRing(); var count = 0 }
    static let rereadThresholdSeconds: Double = 2.0
    static let maxEntries = 262_144
    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ track: Track, pts: Double, bytes: Int) {
        guard pts.isFinite, bytes > 0 else { return }
        state.withLock { s in
            func push(into ring: inout TrackRing) {
                if let newest = ring.lastPTS, pts < newest - Self.rereadThresholdSeconds {
                    let cut = ring.lowerBound(pts)
                    s.count -= ring.count - cut; ring.truncate(to: cut)
                }
                var index = ring.count
                while index > 0, ring[index - 1].pts > pts { index -= 1 }
                if index > 0, ring[index - 1].pts == pts { ring[index - 1].bytes = bytes; return }
                guard s.count < Self.maxEntries else { return }
                ring.insert(Entry(pts: pts, bytes: bytes), at: index); s.count += 1
            }
            if track == .video { push(into: &s.video) } else { push(into: &s.audio) }
        }
    }

    func consume(from: Double, to: Double) -> Int64 {
        state.withLock { s in
            func take(_ ring: inout TrackRing) -> Int64 {
                let start = ring.lowerBound(from), end = ring.lowerBound(to)
                var total: Int64 = 0
                if start < end { for i in start..<end { total += Int64(ring[i].bytes) } }
                if end > 0 { ring.dropFirst(end); s.count -= end }
                return total
            }
            return take(&s.video) + take(&s.audio)
        }
    }

    func discard(below pts: Double) {
        state.withLock { s in
            let v = s.video.lowerBound(pts); if v > 0 { s.video.dropFirst(v); s.count -= v }
            let a = s.audio.lowerBound(pts); if a > 0 { s.audio.dropFirst(a); s.count -= a }
        }
    }

    var entryCount: Int { state.withLock(\.count) }
}

/// AE#514: rolling 10-tick instant and lifetime mean bitrate over media crossed by the playhead.
struct PlayedBitrateMeter {
    static let maxRate: Double = 4.0, stepSlackSeconds: Double = 0.5
    static let windowTicks = 10

    private var lastPlayhead: Double?
    private var window = Array(repeating: (bytes: Int64(0), seconds: 0.0), count: windowTicks)
    private var windowIndex = 0, windowCount = 0
    private(set) var lifetimeBytes: Int64 = 0, lifetimeSeconds: Double = 0

    mutating func advance(to playhead: Double?, wallSeconds: Double, ledger: PlayedMediaLedger) {
        guard let playhead, playhead.isFinite else { return }
        defer { lastPlayhead = playhead }
        guard let last = lastPlayhead else { ledger.discard(below: playhead); return }
        let step = playhead - last
        guard step != 0 else { return }
        guard step > 0, step <= max(0, wallSeconds) * Self.maxRate + Self.stepSlackSeconds else {
            ledger.discard(below: playhead); return
        }
        let bytes = ledger.consume(from: last, to: playhead)
        guard bytes > 0 else { return }
        lifetimeBytes += bytes; lifetimeSeconds += step
        window[windowIndex] = (bytes, step)
        windowIndex = (windowIndex + 1) % Self.windowTicks
        if windowCount < Self.windowTicks { windowCount += 1 }
    }

    var instantMbps: Double? {
        guard windowCount > 0 else { return nil }
        var bytes: Int64 = 0, seconds = 0.0
        for i in 0..<windowCount { bytes += window[i].bytes; seconds += window[i].seconds }
        return Self.mbps(bytes: bytes, seconds: seconds)
    }

    var averageMbps: Double? { Self.mbps(bytes: lifetimeBytes, seconds: lifetimeSeconds) }

    private static func mbps(bytes: Int64, seconds: Double) -> Double? {
        seconds > 0 && bytes > 0 ? Double(bytes) * 8.0 / seconds / 1_000_000.0 : nil
    }
}
