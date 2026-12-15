import Foundation

/// Thread-safe seekable `IOReader` over a local file backed by `FileHandle` (autoreleased per read, #243).
final class FileIOReader: IOReader, @unchecked Sendable {
    private let handle: FileHandle, url: URL, size: Int64, lock = NSLock()

    init?(url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        self.handle = h; self.url = url
        self.size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size n: Int32) -> Int32 {
        guard let buffer, n > 0 else { return -1 }
        return lock.withLock {
            autoreleasepool {
                guard let data = try? handle.read(upToCount: Int(n)) else { return -1 }
                if data.isEmpty { return 0 }
                data.copyBytes(to: buffer, count: data.count); return Int32(data.count)
            }
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return size }
        return lock.withLock {
            let target: Int64
            switch whence {
            case SEEK_SET: target = offset; case SEEK_CUR: target = Int64((try? handle.offset()) ?? 0) + offset; case SEEK_END: target = size + offset
            default: return -1
            }
            guard target >= 0 else { return -1 }
            do { try handle.seek(toOffset: UInt64(target)); return target } catch { return -1 }
        }
    }
    func close() { try? handle.close() }
    func makeIndependentReader() -> IOReader? { FileIOReader(url: url) }
}
