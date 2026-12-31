import Darwin

/// Asks the system not to keep a session's segment files in its file cache on tvOS.
///
/// Reading ahead writes more than a gigabyte in the first minute of a large 4K
/// film, and a host's controls then waited up to 2.7 s while their code was read
/// back. Every segment needs it: with the first ones after each seek still cached,
/// a run of skips made the controls slow again (docs/measurements.md).
enum SegmentFileCaching {
    #if os(tvOS)
    static let isActive = true
    #else
    static let isActive = false
    #endif

    /// Sets `F_NOCACHE` for reads and writes on `fd`. A refusal only means the file is cached as usual.
    /// A segment that is mapped instead of read still passes through the cache.
    /// Returns whether it was set.
    @discardableResult
    static func bypass(_ fd: Int32, when active: Bool = isActive) -> Bool {
        guard active, fd >= 0 else { return false }
        if fcntl(fd, F_NOCACHE, 1) != -1 { return true }
        let code = errno
        EngineLog.emitLazy("[SegmentFileCaching] F_NOCACHE refused errno=\(code)", category: .session)
        return false
    }
}
