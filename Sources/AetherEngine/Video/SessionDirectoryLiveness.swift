import Darwin
import Foundation

/// AE#451 / SEG-105: flock(2) liveness marker (`session.lock`) and bounded crash-remnant sweep
/// shared by `SegmentCache` and the software packet spool (compiled standalone by packet-spool scripts).
enum SessionDirectoryLiveness {
    static let markerName = "session.lock"
    static let staleAge: TimeInterval = 3600

    struct SweepResult: Sendable, Equatable {
        let inspectedCount: Int
        let removedCount: Int
        let failureCount: Int
    }

    static func acquire(sessionDir: URL, logPrefix: String) -> Int32 {
        let path = sessionDir.appendingPathComponent(markerName).path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            EngineLog.emitLazy("\(logPrefix) live marker open failed at \(path): errno=\(errno)", category: .session)
            return -1
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            EngineLog.emitLazy("\(logPrefix) live marker lock failed at \(path): errno=\(errno)", category: .session)
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    static func isLive(_ entry: URL) -> Bool {
        let path = entry.appendingPathComponent(markerName).path
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return true
    }

    static func acquireExclusive(sessionDir: URL) throws -> Int32 {
        let path = sessionDir.appendingPathComponent(markerName).path
        let fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    static func sweepStale(
        base: URL, currentSession: String?, now: Date = Date(),
        maxEntries: Int, maxRemovals: Int,
        isCandidate: (String) -> Bool = { _ in true },
        logPrefix: String
    ) -> SweepResult {
        guard maxEntries > 0, maxRemovals > 0 else {
            return SweepResult(inspectedCount: 0, removedCount: 0, failureCount: 0)
        }
        var failures = 0
        guard let entries = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
            errorHandler: { _, _ in failures += 1; return false }
        ) else {
            return SweepResult(inspectedCount: 0, removedCount: 0, failureCount: max(1, failures))
        }
        let cutoff = now.addingTimeInterval(-staleAge).timeIntervalSince1970
        var inspected = 0
        var removed = 0
        while inspected < maxEntries, let entry = entries.nextObject() as? URL {
            let name = entry.lastPathComponent
            guard name != currentSession, isCandidate(name) else { continue }
            inspected += 1
            guard removed < maxRemovals else { continue }
            var info = stat()
            guard lstat(entry.path, &info) == 0 else { failures += 1; continue }
            let created = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
            guard info.st_mode & S_IFMT == S_IFDIR, created < cutoff else { continue }
            let dirFD = open(entry.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dirFD >= 0 else { failures += 1; continue }
            defer { Darwin.close(dirFD) }
            let markerFD = openat(dirFD, markerName, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard markerFD >= 0 else { failures += 1; continue }
            defer { Darwin.close(markerFD) }
            guard flock(markerFD, LOCK_EX | LOCK_NB) == 0 else {
                if errno != EWOULDBLOCK && errno != EAGAIN { failures += 1 }
                EngineLog.emitLazy("\(logPrefix) sweep spared live session dir \(name)", category: .session, level: .verbose)
                continue
            }
            var held = stat()
            var named = stat()
            guard fstat(dirFD, &held) == 0, lstat(entry.path, &named) == 0,
                  named.st_mode & S_IFMT == S_IFDIR,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
                failures += 1
                continue
            }
            do { try FileManager.default.removeItem(at: entry); removed += 1 } catch { failures += 1 }
        }
        return SweepResult(inspectedCount: inspected, removedCount: removed, failureCount: failures)
    }
}
