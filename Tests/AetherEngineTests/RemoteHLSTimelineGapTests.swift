import Foundation
import Testing
@testable import AetherEngine

/// The gap prefix that puts a stream starting mid-item on the item's timeline. The input is the
/// shape Silo f87aae6a serves for a copy remux resumed at 40 s (origin 31.25), URIs shortened.
struct RemoteHLSTimelineGapTests {

    static let silo = """
    #EXTM3U
    #EXT-X-VERSION:7
    #EXT-X-PLAYLIST-TYPE:EVENT
    #EXT-X-START:TIME-OFFSET=0.001,PRECISE=YES
    #EXT-X-TARGETDURATION:10
    #EXT-X-MEDIA-SEQUENCE:15
    #EXT-X-INDEPENDENT-SEGMENTS
    #EXT-X-MAP:URI="segment/init.mp4"
    #EXTINF:10.417000,
    segment/seg_00015.m4s
    #EXTINF:10.416000,
    segment/seg_00016.m4s
    """

    static let siloGap = [
        "#EXT-X-GAP", "#EXTINF:10.000,", "aether-timeline-gap/0",
        "#EXT-X-GAP", "#EXTINF:10.000,", "aether-timeline-gap/1",
        "#EXT-X-GAP", "#EXTINF:10.000,", "aether-timeline-gap/2",
        "#EXT-X-GAP", "#EXTINF:1.250,", "aether-timeline-gap/3",
    ]

    static func lines(_ s: String) -> [String] { s.components(separatedBy: "\n") }

    @Test("Silo's playlist gets four gap entries summing to the origin, right after the map", .timeLimit(.minutes(3)))
    func siloPlaylistGetsFourGapEntries() throws {
        let out = Self.lines(try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25))
        let map = out.firstIndex(of: #"#EXT-X-MAP:URI="segment/init.mp4""#)!
        let first = out.firstIndex(of: "#EXTINF:10.417000,")!
        #expect(Array(out[(map + 1)..<first]) == Self.siloGap)
    }

    @Test("a start offset counted from the front moves by the origin", .timeLimit(.minutes(3)))
    func startOffsetMovesByOrigin() throws {
        let out = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25)
        #expect(out.contains("#EXT-X-START:TIME-OFFSET=31.251,PRECISE=YES"))
        #expect(!out.contains("TIME-OFFSET=0.001"))
    }

    @Test("a start offset counted from the end stays", .timeLimit(.minutes(3)))
    func negativeStartStays() throws {
        let input = Self.silo.replacingOccurrences(of: "TIME-OFFSET=0.001", with: "TIME-OFFSET=-12")
        #expect(try RemoteHLSTimelineGap.prefixed(input, origin: 31.25).contains("#EXT-X-START:TIME-OFFSET=-12,PRECISE=YES"))
    }

    @Test("the media sequence is the origin's, and no discontinuity is added", .timeLimit(.minutes(3)))
    func mediaSequenceKept() throws {
        let out = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25)
        #expect(out.contains("#EXT-X-MEDIA-SEQUENCE:15"))
        #expect(!out.contains("EXT-X-DISCONTINUITY"))
    }

    @Test("A gap preserves each segment's original AES-128 IV across key changes",
          .timeLimit(.minutes(3)), arguments: [0, 15])
    func sequenceIVs(start: Int) throws {
        let sequence = start == 0 ? "" : "#EXT-X-MEDIA-SEQUENCE:\(start)"
        let input = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        \(sequence)
        #EXT-X-KEY:METHOD=AES-128,URI="first,key"
        #EXTINF:10,
        a.ts
        #EXTINF:10,
        b.ts
        #EXT-X-KEY:METHOD=AES-128,URI="explicit",IV=0x000000000000000000000000000000ff
        #EXTINF:10,
        c.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:10,
        d.ts
        #EXTINF:10,
        #EXT-X-KEY:METHOD=AES-128,URI="last"
        e.ts
        #EXT-X-ENDLIST
        """
        let output = try RemoteHLSTimelineGap.prefixed(input, origin: 31.25)
        guard case .media(let before) = try HLSPlaylistParser.parse(input),
              case .media(let after) = try HLSPlaylistParser.parse(output) else {
            Issue.record("expected media playlists")
            return
        }
        #expect(after.segments.count == before.segments.count + 4)
        #expect(after.segments.prefix(4).allSatisfy { $0.crypt == nil })
        #expect(Array(after.segments.dropFirst(4)) == before.segments)
    }

    @Test("Invalid target durations fail before gap construction", .timeLimit(.minutes(3)),
          arguments: ["inf", "nan", "1e20", "1e17", "604801"])
    func invalidTarget(_ target: String) {
        let input = Self.silo.replacingOccurrences(of: "TARGETDURATION:10", with: "TARGETDURATION:" + target)
        #expect(throws: HLSIngestError.self) { try RemoteHLSTimelineGap.prefixed(input, origin: 31.25) }
    }

    @Test("without a map the gap goes right before the first segment", .timeLimit(.minutes(3)))
    func noMapInsertsBeforeFirstSegment() throws {
        let input = Self.silo.replacingOccurrences(of: "#EXT-X-MAP:URI=\"segment/init.mp4\"\n", with: "")
        let out = Self.lines(try RemoteHLSTimelineGap.prefixed(input, origin: 31.25))
        let first = out.firstIndex(of: "#EXTINF:10.417000,")!
        #expect(Array(out[(first - Self.siloGap.count)..<first]) == Self.siloGap)
        #expect(out[first - Self.siloGap.count - 1] == "#EXT-X-INDEPENDENT-SEGMENTS")
    }

    @Test("an EVENT refresh with more segments keeps every earlier line", .timeLimit(.minutes(3)))
    func refreshKeepsPrefix() throws {
        let first = Self.lines(try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25))
        let refreshed = Self.silo + "\n#EXTINF:10.417000,\nsegment/seg_00017.m4s\n#EXT-X-ENDLIST"
        let second = Self.lines(try RemoteHLSTimelineGap.prefixed(refreshed, origin: 31.25))
        #expect(Array(second.prefix(first.count)) == first)
    }

    @Test("a master playlist is left alone", .timeLimit(.minutes(3)))
    func masterIsUntouched() throws {
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nmedia.m3u8\n"
        #expect(try RemoteHLSTimelineGap.prefixed(master, origin: 31.25) == master)
    }

    @Test("an origin that is a whole number of targets gets no empty entry", .timeLimit(.minutes(3)))
    func exactMultiple() throws {
        let out = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 20)
        #expect(out.components(separatedBy: "#EXT-X-GAP").count - 1 == 2)
        #expect(out.components(separatedBy: "#EXTINF:10.000,").count - 1 == 2)
        #expect(!out.contains("#EXTINF:0.000,"))
    }

    @Test("no origin, no change", .timeLimit(.minutes(3)))
    func zeroOriginIsIdentity() throws {
        #expect(try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 0) == Self.silo)
    }

    @Test("CRLF input gets the same entries, written with LF", .timeLimit(.minutes(3)))
    func crlfInput() throws {
        let crlf = Self.silo.replacingOccurrences(of: "\n", with: "\r\n")
        let expected = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25)
        #expect(try RemoteHLSTimelineGap.prefixed(crlf, origin: 31.25) == expected)
    }

    @Test("the gap entries sum to the origin to the millisecond", .timeLimit(.minutes(3)))
    func sumIsExact() throws {
        let out = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 2400.437)
        let lines = Self.lines(out)
        var sum = 0
        for (i, line) in lines.enumerated() where line == "#EXT-X-GAP" {
            let value = lines[i + 1].dropFirst("#EXTINF:".count).dropLast()
            sum += Int((Double(value)! * 1000).rounded())
        }
        #expect(sum == 2_400_437)
    }

    @Test("the gap needs protocol version 8, so a lower version is raised and a higher one kept", .timeLimit(.minutes(3)))
    func versionRaisedForGap() throws {
        let out = try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25)
        #expect(out.contains("#EXT-X-VERSION:8"))
        #expect(!out.contains("#EXT-X-VERSION:7"))
        let nine = Self.silo.replacingOccurrences(of: "#EXT-X-VERSION:7", with: "#EXT-X-VERSION:9")
        #expect(try RemoteHLSTimelineGap.prefixed(nine, origin: 31.25).contains("#EXT-X-VERSION:9"))
        let none = Self.silo.replacingOccurrences(of: "#EXT-X-VERSION:7\n", with: "")
        let lines = Self.lines(try RemoteHLSTimelineGap.prefixed(none, origin: 31.25))
        #expect(lines.prefix(2) == ["#EXTM3U", "#EXT-X-VERSION:8"])
    }

    @Test("a growing playlist that lists no segment yet already gets the gap and the moved start", .timeLimit(.minutes(3)))
    func emptyMediaPlaylistGetsPrefix() throws {
        let empty = Self.lines(Self.silo).prefix(8).joined(separator: "\n")
        let out = Self.lines(try RemoteHLSTimelineGap.prefixed(empty, origin: 31.25))
        #expect(Array(out.suffix(Self.siloGap.count)) == Self.siloGap)
        #expect(out.contains("#EXT-X-START:TIME-OFFSET=31.251,PRECISE=YES"))
        let refreshed = Self.lines(try RemoteHLSTimelineGap.prefixed(Self.silo, origin: 31.25))
        #expect(Array(refreshed.prefix(out.count)) == out, "the first segment only extends it")
    }

    @Test("a fractional target duration never yields an entry longer than it", .timeLimit(.minutes(3)))
    func fractionalTargetFloors() throws {
        let input = Self.silo.replacingOccurrences(of: "#EXT-X-TARGETDURATION:10", with: "#EXT-X-TARGETDURATION:6.5")
        let out = try RemoteHLSTimelineGap.prefixed(input, origin: 31.25)
        #expect(out.components(separatedBy: "#EXTINF:6.000,").count - 1 == 5)
        #expect(out.contains("#EXTINF:1.250,"))
    }
}
