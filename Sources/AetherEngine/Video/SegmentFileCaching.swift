import Darwin

/// Keeps the segments a session writes out of the system's file cache on tvOS.
///
/// Reading ahead writes more than a gigabyte in the first minute of a large 4K
/// film. All of it used to stay in the file cache, and the system took those
/// pages from the host: its interface then waited up to 3 s for its own code to
/// be read back. Leaving the first segments after each seek in the cache was
/// not enough: a run of skips filled it again.
enum SegmentFileCaching {
    #if os(tvOS)
    static let isActive = true
    #else
    static let isActive = false
    #endif

    /// Reads and writes on `fd` leave nothing in the cache. What is there already is still used.
    static func bypass(_ fd: Int32) {
        guard isActive, fd >= 0, fcntl(fd, F_NOCACHE, 1) != 0 else { return }
        EngineLog.emitLazy("[SegmentFileCaching] F_NOCACHE refused errno=\(errno)", category: .session)
    }
}
