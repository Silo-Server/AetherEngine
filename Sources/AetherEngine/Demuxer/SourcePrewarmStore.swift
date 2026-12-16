import Foundation

/// Prewarmed head/tail byte spans for a source not yet playing (#551, #860).
struct PrewarmedSource: Sendable {
    let head: ResidentSpan, tail: ResidentSpan?, contentLength: Int64, requestHeaders: [String: String], resolvedURL: URL?
    var contentType: String? = nil
    var byteCount: Int { head.data.count + (tail?.data.count ?? 0) }
}

/// Process-wide, URL-keyed LRU store of prewarmed source bytes (#551); clears on memory pressure.
final class SourcePrewarmStore: @unchecked Sendable {
    static let shared = SourcePrewarmStore(), defaultTotalByteCap = 64 * 1024 * 1024
    private let lock = NSLock(), totalByteCap: Int, pressureSource: DispatchSourceMemoryPressure
    private var entries: [String: PrewarmedSource] = [:], order: [String] = [], _retainedBytes = 0

    init(totalByteCap: Int = SourcePrewarmStore.defaultTotalByteCap) {
        self.totalByteCap = totalByteCap
        pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: DispatchQueue.global(qos: .utility))
        pressureSource.setEventHandler { [weak self] in
            guard let self, self.retainedBytes > 0 else { return }
            EngineLog.emitLazy("[SourcePrewarm] memory pressure: dropping \(self.retainedBytes) warmed bytes (#551)", category: .demux)
            self.clear()
        }
        pressureSource.resume()
    }
    deinit { pressureSource.cancel() }

    var retainedBytes: Int { lock.withLock { _retainedBytes } }
    func isWarm(for url: URL) -> Bool { lock.withLock { entries[url.absoluteString] != nil } }
    func clear() { lock.withLock { entries.removeAll(); order.removeAll(); _retainedBytes = 0 } }

    @discardableResult
    func store(_ source: PrewarmedSource, for url: URL) -> Bool {
        let key = url.absoluteString
        return lock.withLock {
            guard source.byteCount <= totalByteCap else { return false }
            removeLocked(key)
            while _retainedBytes + source.byteCount > totalByteCap, let oldest = order.first { removeLocked(oldest) }
            entries[key] = source; order.append(key); _retainedBytes += source.byteCount
            return true
        }
    }

    func take(for url: URL) -> PrewarmedSource? {
        let key = url.absoluteString
        return lock.withLock { guard let hit = entries[key] else { return nil }; removeLocked(key); return hit }
    }

    private func removeLocked(_ key: String) {
        guard let existing = entries.removeValue(forKey: key) else { return }
        _retainedBytes -= existing.byteCount
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
    }
}
