import Foundation

/// Shared prefix-sum seek and span-crossing read mechanics for `ConcatIOReader` and `MultiFileConcatIOReader`.
struct ConcatStreamCore {
    let starts: [Int64], sizes: [Int64], totalLength: Int64
    var position: Int64 = 0

    init(sizes: [Int64]) {
        self.sizes = sizes
        var starts: [Int64] = [], cursor: Int64 = 0
        starts.reserveCapacity(sizes.count)
        for s in sizes {
            starts.append(cursor)
            let (sum, ov) = cursor.addingReportingOverflow(max(0, s))
            cursor = ov ? Int64.max : sum
        }
        self.starts = starts; self.totalLength = cursor
    }

    mutating func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return totalLength }
        let target: Int64
        switch whence {
        case SEEK_SET: target = offset; case SEEK_CUR: target = position + offset; case SEEK_END: target = totalLength + offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        position = min(target, totalLength); return position
    }

    private func spanIndex(for pos: Int64) -> Int {
        var lo = 0, hi = starts.count
        while lo < hi { let mid = lo + (hi - lo) / 2; if starts[mid] <= pos { lo = mid + 1 } else { hi = mid } }
        return max(0, lo - 1)
    }

    mutating func read(into buffer: UnsafeMutablePointer<UInt8>, size: Int32,
                       readSpan: (_ index: Int, _ intra: Int64, _ dst: UnsafeMutablePointer<UInt8>, _ want: Int64) -> Int64) -> Int32 {
        guard position < totalLength else { return 0 }
        var index = spanIndex(for: position), got: Int64 = 0
        let toRead = min(Int64(size), totalLength - position)
        while got < toRead, index < sizes.count {
            let intra = position + got - starts[index], want = min(toRead - got, sizes[index] - intra)
            if want <= 0 { index += 1; continue }
            let n = readSpan(index, intra, buffer.advanced(by: Int(got)), want)
            if n < 0 { if got > 0 { position += got; return Int32(got) }; return -1 }
            got += n; if n < want { break }; index += 1
        }
        position += got; return Int32(got)
    }

    static func readFull(from reader: IOReader, at offset: Int64, into dst: UnsafeMutablePointer<UInt8>, want: Int64) -> Int64 {
        guard reader.seek(offset: offset, whence: SEEK_SET) >= 0 else { return -1 }
        var chunk: Int64 = 0
        while chunk < want {
            let n = reader.read(dst.advanced(by: Int(chunk)), size: Int32(want - chunk))
            if n == 0 { break }; if n < 0 { return chunk > 0 ? chunk : -1 }
            chunk += Int64(n)
        }
        return chunk
    }
}

/// Synthetic `IOReader` concatenating byte extents of one base reader into one seekable stream.
final class ConcatIOReader: IOReader, SourceTransferCounting, @unchecked Sendable {
    struct Extent { let offset: Int64, length: Int64 }
    private let base: IOReader, extents: [Extent], totalLength: Int64, lock = NSLock()
    private var core: ConcatStreamCore

    init(base: IOReader, extents: [(offset: Int64, length: Int64)]) {
        self.base = base; self.extents = extents.map { Extent(offset: $0.offset, length: $0.length) }
        let core = ConcatStreamCore(sizes: extents.map(\.length))
        self.core = core; self.totalLength = core.totalLength
    }

    var sourceBytesFetched: Int64 { (base as? SourceTransferCounting)?.sourceBytesFetched ?? 0 }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return lock.withLock {
            core.read(into: buffer, size: size) { idx, intra, dst, want in
                ConcatStreamCore.readFull(from: base, at: extents[idx].offset + intra, into: dst, want: want)
            }
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { whence == 65536 ? totalLength : lock.withLock { core.seek(offset: offset, whence: whence) } }
    func close() {}
    func cancel() { base.cancel() }
    func makeIndependentReader() -> IOReader? { base.makeIndependentReader().map { ConcatIOReader(base: $0, extents: extents.map { ($0.offset, $0.length) }) } }
}

/// Concatenates independent disc-folder clip files with bounded LRU open handles (`openLimit = 3`).
final class MultiFileConcatIOReader: IOReader, SourceTransferCounting, @unchecked Sendable {
    struct Segment { let path: String; let size: Int64; var offset: Int64 = 0 }
    static let openLimit = 3

    private let segments: [Segment], totalLength: Int64, opener: @Sendable (String) -> IOReader?, ioLock = NSLock(), stateLock = NSLock()
    private var core: ConcatStreamCore, open: [Int: IOReader] = [:], recent: [Int] = [], retiredSourceBytes: Int64 = 0, cancelGeneration = 0

    init(segments: [Segment], opener: @escaping @Sendable (String) -> IOReader?) {
        self.segments = segments; self.opener = opener
        let core = ConcatStreamCore(sizes: segments.map(\.size))
        self.core = core; self.totalLength = core.totalLength
    }

    var discImageProbeEnabled: Bool { false }
    var sourceBytesFetched: Int64 { stateLock.withLock { retiredSourceBytes + open.values.reduce(0) { $0 + Self.fetched($1) } } }
    private static func fetched(_ reader: IOReader) -> Int64 { (reader as? SourceTransferCounting)?.sourceBytesFetched ?? 0 }

    private func reader(for index: Int) -> IOReader? {
        let lookup: (existing: IOReader?, gen: Int) = stateLock.withLock {
            if let hit = open[index] { recent.removeAll { $0 == index }; recent.append(index); return (hit, cancelGeneration) }
            return (nil, cancelGeneration)
        }
        if let existing = lookup.existing { return existing }
        guard let fresh = opener(segments[index].path) else { return nil }
        let (cancelled, evicted): (Bool, [IOReader]) = stateLock.withLock {
            let c = cancelGeneration != lookup.gen
            open[index] = fresh; recent.append(index)
            var dropped: [IOReader] = []
            while recent.count > Self.openLimit {
                if let gone = open.removeValue(forKey: recent.removeFirst()) { retiredSourceBytes += Self.fetched(gone); dropped.append(gone) }
            }
            return (c, dropped)
        }
        evicted.forEach { $0.close() }; if cancelled { fresh.cancel() }; return fresh
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return ioLock.withLock {
            core.read(into: buffer, size: size) { idx, intra, dst, want in
                guard let seg = reader(for: idx) else { return -1 }
                return ConcatStreamCore.readFull(from: seg, at: segments[idx].offset + intra, into: dst, want: want)
            }
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { whence == 65536 ? totalLength : ioLock.withLock { core.seek(offset: offset, whence: whence) } }

    func close() {
        ioLock.withLock {
            let readers: [IOReader] = stateLock.withLock {
                let all = Array(open.values)
                retiredSourceBytes += all.reduce(0) { $0 + Self.fetched($1) }; open.removeAll(); recent.removeAll(); return all
            }
            readers.forEach { $0.close() }
        }
    }

    func cancel() { stateLock.withLock { () -> [IOReader] in cancelGeneration &+= 1; return Array(open.values) }.forEach { $0.cancel() } }
    func makeIndependentReader() -> IOReader? { MultiFileConcatIOReader(segments: segments, opener: opener) }
}
