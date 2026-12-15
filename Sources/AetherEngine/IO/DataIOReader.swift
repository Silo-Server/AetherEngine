import Foundation

/// Thread-safe in-memory `IOReader` over immutable `Data` parts read back to back without heap concatenation.
final class DataIOReader: IOReader, @unchecked Sendable {
    private let parts: [Data], partStarts: [Int], totalCount: Int, lock = NSLock()
    private var position = 0

    convenience init(data: Data) { self.init(parts: [data]) }
    init(parts: [Data]) {
        self.parts = parts
        var starts: [Int] = [], offset = 0
        for p in parts { starts.append(offset); offset += p.count }
        self.partStarts = starts; self.totalCount = offset
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return lock.withLock {
            guard position < totalCount else { return 0 }
            let n = min(Int(size), totalCount - position)
            var copied = 0, idx = partStarts.lastIndex(where: { $0 <= position }) ?? 0
            while copied < n, idx < parts.count {
                let p = parts[idx], off = position + copied - partStarts[idx], take = min(n - copied, p.count - off)
                if take > 0 {
                    let lo = p.startIndex + off
                    p.copyBytes(to: UnsafeMutableBufferPointer(start: buffer + copied, count: take), from: lo..<(lo + take))
                    copied += take
                }
                idx += 1
            }
            position += copied; return Int32(copied)
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return Int64(totalCount) }
        return lock.withLock {
            let target: Int
            switch whence {
            case SEEK_SET: target = Int(offset); case SEEK_CUR: target = position + Int(offset); case SEEK_END: target = totalCount + Int(offset)
            default: return -1
            }
            guard target >= 0 else { return -1 }
            position = min(target, totalCount); return Int64(position)
        }
    }
    func close() {}
}
