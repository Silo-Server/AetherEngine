import Foundation
import AetherEngine

/// Bridges a `ByteRangeSource` into the engine's `IOReader` with a 6 MiB sliding read-ahead buffer so
/// sequential 32 KB FFmpeg reads hit memory without per-read SMB2 round-trips or `Task` allocations.
public final class SMBIOReader: IOReader, @unchecked Sendable {
    private struct Chunk { let start: Int64, data: Data; var end: Int64 { start + Int64(data.count) } }

    private let source: ByteRangeSource, ownsSource: Bool
    public let discImageProbeEnabled: Bool
    private static let chunkSize = 1 * 1024 * 1024, maxBufferBytes = 6 * 1024 * 1024, avseekSize: Int32 = 65536

    private let cond = NSCondition()
    private var position: Int64 = 0, fetchOffset: Int64 = 0, chunks: [Chunk] = [], prefetchTask: Task<Void, Never>?
    private var generation: UInt64 = 0, cancelGeneration: UInt64 = 0, eof = false, pendingError: Error?, didClose = false

    /// - Parameter discImageProbeEnabled: Keep enabled for an SMB path that is a raw ISO/UDF disc
    ///   image. Set to `false` for an ordinary media file to avoid sparse signature reads before probing.
    public init(source: ByteRangeSource, ownsSource: Bool = true, discImageProbeEnabled: Bool = true) {
        self.source = source; self.ownsSource = ownsSource; self.discImageProbeEnabled = discImageProbeEnabled
    }

    deinit {
        cond.lock(); let task = prefetchTask; prefetchTask = nil; chunks.removeAll(keepingCapacity: false); cond.unlock()
        task?.cancel()
    }

    public func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return 0 }
        let want = Int(size)
        cond.lock()
        let startCancelGen = cancelGeneration
        while true {
            if didClose || cancelGeneration != startCancelGen { cond.unlock(); return -1 }
            if position >= source.byteSize { cond.unlock(); return 0 }
            trimConsumedLocked()
            if let first = chunks.first, position >= first.start, position < first.end {
                let copied = autoreleasepool { () -> Int in
                    var total = 0
                    while total < want, let head = chunks.first, position >= head.start, position < head.end {
                        let local = Int(position - head.start), take = min(want - total, head.data.count - local)
                        let s = head.data.startIndex + local
                        head.data.copyBytes(to: buffer.advanced(by: total), from: s..<(s + take))
                        total += take; position += Int64(take)
                        if position >= head.end { chunks.removeFirst() }
                    }
                    return total
                }
                if !eof, pendingError == nil, fetchOffset < source.byteSize,
                   fetchOffset - position <= Int64(Self.maxBufferBytes - Self.chunkSize) { startPrefetchLocked() }
                cond.unlock(); return Int32(copied)
            }
            if let error = pendingError {
                let failOffset = position; pendingError = nil; cond.unlock()
                EngineLog.emit("[SMBIOReader] read failed at offset \(failOffset): \(error.localizedDescription)", category: .demux, level: .verbose)
                return -1
            }
            if eof { cond.unlock(); return 0 }
            if chunks.isEmpty && prefetchTask == nil { fetchOffset = position }
            startPrefetchLocked(); cond.wait()
        }
    }

    public func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == Self.avseekSize { return source.byteSize }
        cond.lock()
        let candidate: Int64
        switch whence {
        case Int32(SEEK_SET): candidate = offset; case Int32(SEEK_CUR): candidate = position + offset; case Int32(SEEK_END): candidate = source.byteSize + offset
        default: cond.unlock(); return -1
        }
        guard candidate >= 0 else { cond.unlock(); return -1 }
        let withinWindow = chunks.first.map { candidate >= $0.start && (candidate < fetchOffset || (pendingError == nil && candidate == fetchOffset)) }
            ?? (prefetchTask != nil && pendingError == nil && candidate == fetchOffset)
        position = candidate
        pendingError = nil
        var taskToCancel: Task<Void, Never>?
        if withinWindow { trimConsumedLocked() }
        else {
            generation &+= 1; taskToCancel = prefetchTask; prefetchTask = nil
            chunks.removeAll(keepingCapacity: false); fetchOffset = candidate; eof = false
        }
        cond.unlock(); taskToCancel?.cancel(); return candidate
    }

    public func cancel() {
        cond.lock()
        cancelGeneration &+= 1; generation &+= 1
        let task = prefetchTask; prefetchTask = nil; chunks.removeAll(keepingCapacity: false); eof = false; pendingError = nil
        cond.broadcast(); cond.unlock(); task?.cancel()
    }

    public func makeIndependentReader() -> IOReader? {
        SMBIOReader(source: source, ownsSource: false, discImageProbeEnabled: discImageProbeEnabled)
    }

    public func close() {
        cond.lock()
        let shouldCloseSource = !didClose && ownsSource
        didClose = true; generation &+= 1
        let task = prefetchTask; prefetchTask = nil; chunks.removeAll(keepingCapacity: false); pendingError = nil
        cond.broadcast(); cond.unlock(); task?.cancel()
        if shouldCloseSource { source.close() }
    }

    private func trimConsumedLocked() { while let first = chunks.first, first.end <= position { chunks.removeFirst() } }

    private func startPrefetchLocked() {
        guard prefetchTask == nil, !didClose, !eof, pendingError == nil, fetchOffset < source.byteSize else { return }
        let gen = generation, src = source
        prefetchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let next = self?.nextFetchRequest(for: gen) else { return }
                let outcome: Result<Data, Error>
                do { outcome = .success(try await src.read(at: next.offset, length: next.length)) } catch { outcome = .failure(error) }
                guard let self, self.commitFetch(outcome, at: next.offset, generation: gen) else { return }
            }
        }
    }

    private func nextFetchRequest(for gen: UInt64) -> (offset: Int64, length: Int)? {
        cond.lock(); defer { cond.unlock() }
        guard generation == gen, !didClose, !eof, pendingError == nil,
              fetchOffset < source.byteSize, fetchOffset - position < Int64(Self.maxBufferBytes) else {
            if generation == gen { prefetchTask = nil; cond.broadcast() }; return nil
        }
        return (fetchOffset, Int(min(Int64(Self.chunkSize), source.byteSize - fetchOffset)))
    }

    private func commitFetch(_ outcome: Result<Data, Error>, at offset: Int64, generation gen: UInt64) -> Bool {
        cond.lock(); defer { cond.unlock() }
        guard generation == gen, !didClose else { return false }
        switch outcome {
        case .failure(let error): pendingError = error; prefetchTask = nil; cond.broadcast(); return false
        case .success(let data):
            guard !data.isEmpty else { eof = true; prefetchTask = nil; cond.broadcast(); return false }
            chunks.append(Chunk(start: offset, data: data)); fetchOffset = offset + Int64(data.count)
            if fetchOffset >= source.byteSize { eof = true; prefetchTask = nil; cond.broadcast(); return false }
            cond.broadcast(); return true
        }
    }
}
