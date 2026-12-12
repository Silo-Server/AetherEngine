import Foundation

/// Puts a remote HLS stream that starts mid-item on the item's timeline (`LoadOptions.timelineOrigin`).
///
/// AVPlayer counts an HLS item from the first entry of its media playlist and ignores the segments'
/// own timestamps for that (measured on macOS 27: a stream stamped from 30 s still plays from 0). So the
/// only way to make its clock, its duration and AVKit's Now Playing read item time is a playlist that
/// starts at item zero: `#EXT-X-GAP` entries covering `0..<origin`, which AVPlayer never fetches, then
/// the real segments. A seek into the gap completes and leaves AVPlayer at rate 0, so the engine keeps
/// seeks out of it (`AetherEngine.timelineGapSeek`).
enum RemoteHLSTimelineGap {

    /// The gap entries' URIs, relative so behind the relay they name the local server, which has no
    /// such route and answers 404 if a player ever asks.
    static let uriPrefix = "aether-timeline-gap/"

    /// Tags that describe the whole playlist. The gap goes after these, so a segment-scoped tag in
    /// front of the first real segment (a key, a date) stays with that segment.
    private static let headerTags = [
        "#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
        "#EXT-X-DISCONTINUITY-SEQUENCE", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-START",
        "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-SERVER-CONTROL", "#EXT-X-PART-INF", "#EXT-X-DEFINE",
        "#EXT-X-ALLOW-CACHE", "#EXT-X-MAP",
    ]

    /// `playlist` with the gap in front of its first segment and a forward `EXT-X-START` moved by
    /// `origin`. A master playlist, or an origin that is not above zero, comes back unchanged. The
    /// prefix depends only on `origin` and the target duration, so every refresh of a growing EVENT
    /// playlist gets the same one and keeps its numbering.
    static func prefixed(_ playlist: String, origin: Double) throws -> String {
        guard origin.isFinite, origin > 0 else { return playlist }
        let lines = playlist.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        // A media playlist names a target duration. One that lists no segment yet (a remux whose first
        // segment is still being written) gets the same prefix, so no refresh disagrees with another.
        guard !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }),
              lines.contains(where: { $0.hasPrefix("#EXT-X-TARGETDURATION:") })
        else { return playlist }
        guard origin <= MediaDurationCeiling.seconds else {
            throw HLSIngestError.playlistInvalid(reason: "timeline origin out of range")
        }
        let target = try targetSeconds(in: lines)
        var output = lines.map(shiftedStart(origin: origin))
        if lines.contains(where: { $0.hasPrefix("#EXT-X-KEY:") }) {
            output = try preservingSequenceIVs(output)
        }
        let firstSegment = output.firstIndex(where: { $0.hasPrefix("#EXTINF") }) ?? output.count
        var insertAt = 0
        for index in 0..<firstSegment where isHeader(output[index]) {
            insertAt = index + 1
        }
        output.insert(contentsOf: gapEntries(origin: origin, targetSeconds: target), at: insertAt)
        return withGapVersion(output).joined(separator: "\n")
    }

    /// `EXT-X-GAP` is protocol version 8. A lower declared version is raised, a missing one written
    /// after `#EXTM3U`, a higher one kept.
    private static func withGapVersion(_ lines: [String]) -> [String] {
        let tag = "#EXT-X-VERSION:"
        var lines = lines
        if let index = lines.firstIndex(where: { $0.hasPrefix(tag) }) {
            let declared = Int(lines[index].dropFirst(tag.count).trimmingCharacters(in: .whitespaces)) ?? 0
            if declared < gapVersion { lines[index] = tag + "\(gapVersion)" }
        } else {
            lines.insert(tag + "\(gapVersion)", at: lines.first == "#EXTM3U" ? 1 : 0)
        }
        return lines
    }

    private static let gapVersion = 8

    private static func isHeader(_ line: String) -> Bool {
        headerTags.contains { line == $0 || line.hasPrefix($0 + ":") }
    }

    private static func targetSeconds(in lines: [String]) throws -> Int {
        let tag = "#EXT-X-TARGETDURATION:"
        guard let line = lines.first(where: { $0.hasPrefix(tag) }),
              let value = Double(line.dropFirst(tag.count).trimmingCharacters(in: .whitespaces)),
              value >= 1, value <= MediaDurationCeiling.seconds else {
            throw HLSIngestError.playlistInvalid(reason: "target duration out of range")
        }
        // A fractional target rounds down so no gap is longer than the target.
        return Int(value)
    }

    /// An implicit AES-128 IV is the segment's original sequence number. The gap shifts those
    /// numbers, so spell out the IV for each affected segment before inserting the prefix.
    private static func preservingSequenceIVs(_ lines: [String]) throws -> [String] {
        let tag = "#EXT-X-MEDIA-SEQUENCE:"
        var sequence = 0
        if let line = lines.first(where: { $0.hasPrefix(tag) }) {
            guard let start = Int(line.dropFirst(tag.count).trimmingCharacters(in: .whitespaces)),
                  start >= 0, start <= Int.max - lines.count else {
                throw HLSIngestError.playlistInvalid(reason: "media sequence out of range")
            }
            sequence = start
        }
        var output: [String] = []
        var implicitKey: String?
        var segmentStart = 0
        var remaining = HLSOriginRelay.maximumHeldBodyBytes
        for line in lines {
            if line.hasPrefix("#EXT-X-KEY:"),
               (HLSPlaylistParser.attribute("KEYFORMAT", in: line) ?? "identity") == "identity" {
                implicitKey = nil
                if HLSPlaylistParser.attribute("METHOD", in: line) == "AES-128",
                   HLSPlaylistParser.attribute("IV", in: line) == nil {
                    implicitKey = line
                    continue
                }
            }
            if line.hasPrefix("#EXTINF:") { segmentStart = output.count }
            if !line.isEmpty, !line.hasPrefix("#") {
                if let implicitKey {
                    // A key can change between EXTINF and the URI. Resolve it at the URI and
                    // keep the new tag next to its segment, even on a key rotation.
                    let iv = String(format: ",IV=0x%032llx", UInt64(sequence))
                    remaining -= implicitKey.utf8.count + iv.utf8.count + 1
                    guard remaining >= 0 else {
                        throw HLSIngestError.playlistInvalid(reason: "timeline key tags exceed playlist budget")
                    }
                    output.insert(implicitKey + iv, at: segmentStart)
                }
                sequence += 1
                segmentStart = output.count + 1
            }
            output.append(line)
        }
        return output
    }

    /// Whole targets, then the remainder, counted in milliseconds so the entries add up to exactly
    /// the origin. No entry is longer than the target duration, which the spec requires.
    private static func gapEntries(origin: Double, targetSeconds: Int) -> [String] {
        let total = Int((origin * 1000).rounded())
        let target = targetSeconds * 1000
        var durations = Array(repeating: target, count: total / target)
        if total % target > 0 { durations.append(total % target) }
        return durations.enumerated().flatMap { index, milliseconds in
            ["#EXT-X-GAP", "#EXTINF:\(seconds(milliseconds)),", "\(uriPrefix)\(index)"]
        }
    }

    /// A start counted from the front (`TIME-OFFSET >= 0`) named a point in the stream, which now sits
    /// `origin` further in. One counted from the end (negative) still names the same point.
    private static func shiftedStart(origin: Double) -> (String) -> String {
        { line in
            let key = "TIME-OFFSET="
            guard line.hasPrefix("#EXT-X-START:"), let range = line.range(of: key) else { return line }
            let valueEnd = line[range.upperBound...].firstIndex(of: ",") ?? line.endIndex
            guard let offset = Double(line[range.upperBound..<valueEnd]),
                  offset >= 0, offset <= MediaDurationCeiling.seconds else { return line }
            let shifted = Int(((offset + origin) * 1000).rounded())
            return line.replacingCharacters(in: range.upperBound..<valueEnd, with: seconds(shifted))
        }
    }

    private static func seconds(_ milliseconds: Int) -> String {
        String(format: "%d.%03d", milliseconds / 1000, milliseconds % 1000)
    }
}
