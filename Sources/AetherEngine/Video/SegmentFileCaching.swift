import Darwin
import os

/// Keeps segment files out of the system's file cache. Reading ahead writes a
/// gigabyte within half a minute for a large 4K film, and each of those pages
/// takes one from the host's code and heap, which then have to be read back
/// from storage while the viewer waits for the interface.
public enum SegmentFileCaching {
    private static let state = OSAllocatedUnfairLock(initialState: true)

    /// For files opened from now on.
    public static var bypassesFileCache: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    static func apply(to fd: Int32) {
        guard fd >= 0, bypassesFileCache else { return }
        _ = fcntl(fd, F_NOCACHE, 1)
    }
}
