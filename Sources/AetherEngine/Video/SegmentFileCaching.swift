import Darwin

/// Keeps segments that play later out of the system's file cache on tvOS.
///
/// Reading ahead writes more than a gigabyte in the first minute of a large 4K
/// film. All of it used to stay in the file cache, and the system took those
/// pages from the host: its interface then waited up to 3 s for its own code to
/// be read back. The segments about to play still go through the cache, so a
/// start and a short skip read from memory.
enum SegmentFileCaching {
    /// A segment further than this past the one being played is written uncached.
    static let cachedLeadSegments = 3

    #if os(tvOS)
    static let isActive = true
    #else
    static let isActive = false
    #endif

    /// `target` is the segment the player asked for last, negative before the first request.
    static func bypassesCache(writing index: Int, target: Int) -> Bool {
        target >= 0 && index - target > cachedLeadSegments
    }

    /// Reads and writes on `fd` leave nothing in the cache. What is there already is still used.
    static func bypass(_ fd: Int32) {
        guard isActive, fd >= 0, fcntl(fd, F_NOCACHE, 1) != 0 else { return }
        EngineLog.emitLazy("[SegmentFileCaching] F_NOCACHE refused errno=\(errno)", category: .session)
    }
}
