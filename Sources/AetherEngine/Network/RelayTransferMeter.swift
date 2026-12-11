import Foundation

/// Silo fork: how long a relay's media bodies spent arriving, and what arrived, counted only while
/// bytes were arriving. `LiveTelemetry.relayMediaReceivedBytes` / `relayMediaReceivingMs` publish it.
///
/// On the native remote HLS route AVPlayer reads from the relay on 127.0.0.1, and its access log times
/// each request from when it was sent. An origin that produces a segment before it answers (an
/// encoder slower than real time, subtitle burn-in, a source read, a transcode node starting) holds
/// that request silent for seconds and then delivers the body at the link's full rate, so the access
/// log's `observedBitrate` reads the origin's work as a slow link. Here a body is timed from its first
/// byte to its last instead, on the relay's own URLSession, so the wait before the first byte never
/// counts.
///
/// A body that arrives in under `minimumReceivingMs` does not count, in bytes or in time: a short body
/// on a warm connection, such as one HLS segment, arrives at the connection's burst rate, which can be
/// twice what the link sustains. The bytes of a body's first chunk do not count either, because they
/// arrived before anything timed them. Time in which several bodies were arriving counts once. These
/// three rules are Silo Android's `PlaybackThroughputMeter`'s. A pause inside a body does count, which
/// keeps the rate a lower bound. Unlike Android's windowed `takeKbps`, these are running totals, so a
/// host that diffs two readings can see a body that reached 1 s add its bytes without the time it
/// shared with a body counted before the earlier reading.
///
/// The segment totals count short bodies the receiving totals leave out, for a host that needs a
/// rate from a link fast enough to deliver every segment in a burst. A body counts there once it has
/// completed: at least `minimumSegmentBytes`, arriving over at least `minimumSegmentReceivingMs` from
/// its first chunk to its last, and ended without an error or a cancellation. A span of a millisecond
/// or two is one burst off a warm connection and says nothing about the link. Overlapping time counts
/// once here too, in a coverage of its own.
final class RelayTransferMeter: @unchecked Sendable {
    struct Totals: Equatable, Sendable {
        var bytes: Int64 = 0
        var receivingMs: Int64 = 0
        /// Bytes (after each body's first chunk) of the completed media bodies that count as segments.
        /// A ratio of differences between two readings can overstate the link's rate: a body that
        /// overlapped one counted earlier adds all its bytes but only the time not covered yet.
        var segmentBytes: Int64 = 0
        /// Union receiving milliseconds of those bodies, each from its first chunk to its last.
        var segmentReceivingMs: Int64 = 0
        /// How many completed media bodies count as segments.
        var segmentCount: Int64 = 0
    }

    /// A body that receives for less than this does not count.
    static let minimumReceivingMs: Int64 = 1_000
    /// A completed body smaller than this (256 KiB) does not count as a segment.
    static let minimumSegmentBytes: Int64 = 262_144
    /// A completed body whose first and last chunks arrived less than this apart does not count as a
    /// segment.
    static let minimumSegmentReceivingMs: Int64 = 10

    /// One body being received. Its fields are the meter's, read and written under its lock.
    final class Transfer {
        fileprivate var firstMs: Int64?
        fileprivate var lastMs: Int64 = 0
        /// Total bytes received, including the first chunk (for size thresholding only).
        fileprivate var totalBytes: Int64 = 0
        /// Bytes after the first chunk.
        fileprivate var bytes: Int64 = 0
        /// How far this body is already counted, once it is.
        fileprivate var countedThroughMs: Int64?
        fileprivate var countedBytes: Int64 = 0
    }

    private let clock: @Sendable () -> Int64
    private let lock = NSLock()
    private var counted = Totals()
    /// The spans already counted, merged, oldest first. Only recent ones can overlap a new span, so
    /// the list is trimmed to `coverageMemoryMs` behind the latest end.
    private var covered: [(start: Int64, end: Int64)] = []
    private var segmentCovered: [(start: Int64, end: Int64)] = []
    private static let coverageMemoryMs: Int64 = 600_000

    init(clock: @escaping @Sendable () -> Int64 = RelayTransferMeter.uptimeMs) {
        self.clock = clock
    }

    static func uptimeMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    func begin() -> Transfer { Transfer() }

    /// Whether a response's body is media the player plays from, and so timed. A playlist is not, by
    /// the same test the relay rewrites it by (a long VOD playlist can be served as `audio/mpegurl`).
    /// A subtitle rendition is not either: a server extracting a track streams it for as long as the
    /// extract takes, so its arrival says how fast the server works, not how fast the link is.
    static func timesBody(url: URL, status: Int, contentType: String?) -> Bool {
        guard (200..<300).contains(status),
              !HLSOriginRelay.looksLikePlaylist(url: url, contentType: contentType)
        else { return false }
        let path = url.path.lowercased()
        if subtitleSuffixes.contains(where: { path.hasSuffix($0) }) { return false }
        let type = (contentType ?? "application/octet-stream")
            .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        return type.hasPrefix("video/") || type.hasPrefix("audio/")
            || type == "application/mp4" || type == "application/octet-stream"
    }

    private static let subtitleSuffixes = [".vtt", ".webvtt", ".srt", ".ttml"]

    /// `bytes` of a body arrived now. Called on the session's delegate queue as each chunk lands.
    func received(_ bytes: Int, on transfer: Transfer) {
        guard bytes > 0 else { return }
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        transfer.totalBytes += Int64(bytes)
        guard let first = transfer.firstMs else {
            transfer.firstMs = now
            transfer.lastMs = now
            return
        }
        transfer.bytes += Int64(bytes)
        transfer.lastMs = max(transfer.lastMs, now)
        guard transfer.lastMs - first >= Self.minimumReceivingMs else { return }
        let from = transfer.countedThroughMs ?? first
        counted.receivingMs += Self.cover(from: from, to: transfer.lastMs, into: &covered)
        counted.bytes += transfer.bytes - transfer.countedBytes
        transfer.countedThroughMs = transfer.lastMs
        transfer.countedBytes = transfer.bytes
    }

    /// The body's task ended with `error`. A body that completed (no error, no cancellation) adds to
    /// the segment totals when it is a segment by the type's rules; any other adds nothing.
    func finish(_ transfer: Transfer, error: Error?) {
        guard error == nil else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let first = transfer.firstMs,
              transfer.totalBytes >= Self.minimumSegmentBytes,
              transfer.lastMs - first >= Self.minimumSegmentReceivingMs
        else { return }
        counted.segmentReceivingMs += Self.cover(from: first, to: transfer.lastMs, into: &segmentCovered)
        counted.segmentBytes += transfer.bytes
        counted.segmentCount += 1
    }

    /// Everything counted so far on this relay.
    var totals: Totals {
        lock.lock()
        defer { lock.unlock() }
        return counted
    }

    /// Adds `start...end` to the covered spans and returns how much of it was not covered yet.
    private static func cover(from start: Int64, to end: Int64, into covered: inout [(start: Int64, end: Int64)]) -> Int64 {
        guard end > start else { return 0 }
        var added = end - start
        var merged = (start: start, end: end)
        var kept: [(start: Int64, end: Int64)] = []
        kept.reserveCapacity(covered.count + 1)
        for span in covered {
            if span.end < merged.start || span.start > merged.end {
                kept.append(span)
                continue
            }
            added -= min(span.end, end) - max(span.start, start)
            merged = (min(merged.start, span.start), max(merged.end, span.end))
        }
        kept.append(merged)
        kept.sort { $0.start < $1.start }
        let horizon = (kept.last?.end ?? end) - Self.coverageMemoryMs
        covered = kept.filter { $0.end >= horizon }
        return max(0, added)
    }
}
