import Foundation

/// Cached disc-recognition metadata (rebuilds a fresh `ConcatIOReader` on cache hit without re-parsing UDF/ISO/MPLS/IFO).
struct DiscRecognition: Sendable {
    let formatHint: String, titles: [DiscTitle], selectedTitleIndex: Int
    let extents: [(offset: Int64, length: Int64)], clipTimeline: [ClipSpan]
    let seekTable: DiscSeekTable?, dvdTimeMap: DVDTimeMap?

    init(formatHint: String, titles: [DiscTitle], selectedTitleIndex: Int,
         extents: [(offset: Int64, length: Int64)], clipTimeline: [ClipSpan] = [],
         seekTable: DiscSeekTable? = nil, dvdTimeMap: DVDTimeMap? = nil) {
        self.formatHint = formatHint; self.titles = titles; self.selectedTitleIndex = selectedTitleIndex
        self.extents = extents; self.clipTimeline = clipTimeline
        self.seekTable = seekTable; self.dvdTimeMap = dvdTimeMap
    }
}

/// Thread-safe LRU cache memoizing `DiscReader.wrap` per source identity and selected title.
enum DiscRecognitionCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: DiscRecognition] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    private static let capacity = 6

    private static func compositeKey(_ key: String, selectTitleID: Int?) -> String { "\(key)#\(selectTitleID ?? -1)" }

    static func lookup(key: String, selectTitleID: Int?) -> DiscRecognition? {
        let ck = compositeKey(key, selectTitleID: selectTitleID)
        return lock.withLock {
            guard let hit = entries[ck] else { return nil }
            if let i = order.firstIndex(of: ck) { order.remove(at: i) }
            order.append(ck); return hit
        }
    }

    static func titles(key: String) -> [DiscTitle]? {
        let prefix = "\(key)#"
        return lock.withLock { order.last(where: { $0.hasPrefix(prefix) }).flatMap { entries[$0]?.titles } }
    }

    static func store(key: String, selectTitleID: Int?, _ recognition: DiscRecognition) {
        let ck = compositeKey(key, selectTitleID: selectTitleID)
        lock.withLock {
            if entries[ck] == nil, order.count >= capacity, let evict = order.first {
                order.removeFirst(); entries[evict] = nil
            }
            entries[ck] = recognition
            if let i = order.firstIndex(of: ck) { order.remove(at: i) }
            order.append(ck)
        }
    }

    static func clear() { lock.withLock { entries.removeAll(); order.removeAll() } }
}
