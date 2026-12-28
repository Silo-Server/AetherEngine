import Foundation
import CoreMedia
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A raw live channel's HEVC decoded in libavcodec, one frame at a time: 51 fps of 59.94 at 2160p on an A12 Apple TV.
@Suite("Annex-B HEVC feeds the hardware decoder")
struct AnnexBHEVCFeedTests {
    // x265, 320x180 Main 10, level 2.0, and the same at 640x360.
    static let small = sets(["40010c01ffff02200000030090000003000003003c959809", "42010102200000030090000003000003003ca00a080b9f6d96566924caf0168080000003008000000f04", "4401c172b46240"])
    static let large = sets(["40010c01ffff02200000030090000003000003003f959809", "42010102200000030090000003000003003fa005020169365959a4932bc05a020000030002000003003c10", "4401c172b46240"])

    static func sets(_ hex: [String]) -> [[UInt8]] {
        hex.map { h in stride(from: 0, to: h.count, by: 2).map { UInt8(h.dropFirst($0).prefix(2), radix: 16)! } }
    }
    private static func annexB(_ nals: [[UInt8]]) -> [UInt8] { nals.flatMap { [0, 0, 0, 1] + $0 } }
    private static func picture(_ type: UInt8) -> [UInt8] { [type << 1, 1, 0xAF, 0x55, 0x80] }
    private static func made() throws -> AnnexBHEVCFeed { try #require(AnnexBHEVCFeed.make(extradata: annexB(small), width: 320, height: 180)).feed }

    /// The sample's NAL unit types and whether it brought another format; nil when it was skipped.
    private func take(_ feed: inout AnnexBHEVCFeed, _ nals: [[UInt8]]) -> (types: [UInt8], format: AnnexBHEVCFeed.Format?)? {
        guard case .sample(let bytes, let format) = Self.annexB(nals).withUnsafeBufferPointer({ feed.take($0) }) else { return nil }
        var types: [UInt8] = [], at = 0
        while at + 4 < bytes.count {
            let count = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            types.append((bytes[at + 4] >> 1) & 0x3F); at += 4 + count
        }
        #expect(at == bytes.count)
        return (types, format)
    }

    @Test func parameterSetsWithStartCodesMakeARecord() throws {
        let made = try #require(AnnexBHEVCFeed.make(extradata: Self.annexB(Self.small), width: 320, height: 180))
        #expect(made.record.first == 1 && VTCapabilityProbe.configRecordCarriesParameterSets(made.record, codecID: AV_CODEC_ID_HEVC))
        #expect(AnnexBHEVCFeed.make(extradata: Self.annexB([Self.small[1]]), width: 320, height: 180) == nil)
        #expect(AnnexBHEVCFeed.make(extradata: made.record, width: 320, height: 180) == nil)
    }

    @Test func theSizeIsWhatIsShown() {
        let small = AnnexBHEVCFeed.pictureSize(sps: Self.small[1]), large = AnnexBHEVCFeed.pictureSize(sps: Self.large[1])
        #expect(small?.width == 320 && small?.height == 180)
        #expect(large?.width == 640 && large?.height == 360)
    }

    @Test func aStreamJoinedAnywhereBeginsAtAKeyFrame() throws {
        var feed = try Self.made()
        #expect(take(&feed, [Self.picture(1)]) == nil)
        #expect(take(&feed, Self.small + [Self.picture(21)])?.types == [32, 33, 34, 21])
        // Pictures that refer to what was before the join.
        #expect(take(&feed, [Self.picture(8)]) == nil && take(&feed, [Self.picture(9)]) == nil)
        #expect(take(&feed, [Self.picture(1)])?.types == [1])
        // Within the stream they have what they refer to.
        #expect(take(&feed, [Self.picture(21)]) != nil && take(&feed, [Self.picture(9)]) != nil)
        feed.restart()
        #expect(take(&feed, [Self.picture(1)]) == nil)
    }

    @Test func delimitersAndDolbyVisionUnitsAreLeftOut() throws {
        var feed = try Self.made()
        let sample = take(&feed, [Self.picture(35), [39 << 1, 1, 4, 1, 0x80], Self.picture(19), Self.picture(62), Self.picture(38)])
        #expect(sample?.types == [39, 19])
    }

    @Test func otherParameterSetsAreAnotherFormatOnce() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + [Self.picture(19)])?.format == nil)
        let changed = take(&feed, Self.large + [Self.picture(19)])?.format
        #expect(changed?.width == 640 && changed?.height == 360 && changed?.record.first == 1)
        #expect(take(&feed, Self.large + [Self.picture(19)])?.format == nil)
    }

    /// A session that was lost, or refuses the format, must not leave the stream without it.
    @Test func aRefusedFormatIsOfferedAgain() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.large + [Self.picture(19)])?.format != nil)
        feed.formatWasRefused()
        #expect(take(&feed, [Self.picture(1)]) == nil)
        #expect(take(&feed, Self.large + [Self.picture(19)])?.format?.width == 640)
    }

    @Test func leadingPicturesAreLeftOutWhereTheSequenceBegins() throws {
        var feed = try Self.made()
        #expect(take(&feed, [Self.picture(19), [36 << 1, 1]]) != nil)
        #expect(take(&feed, [Self.picture(21)]) != nil && take(&feed, [Self.picture(9)]) == nil)
        #expect(take(&feed, [Self.picture(1)]) != nil)
        // A cut that says so itself, and one to other parameter sets.
        #expect(take(&feed, [Self.picture(16)]) != nil && take(&feed, [Self.picture(8)]) == nil)
        #expect(take(&feed, Self.large + [Self.picture(21)]) != nil && take(&feed, [Self.picture(8)]) == nil)
    }

    @Test func captionsComeInTheOrderTheyAreShown() throws {
        var feed = try Self.made()
        func caption(_ value: UInt8) -> [CCDataParser.CCTriplet] { [CCDataParser.CCTriplet(type: 0, data0: value, data1: 0)] }
        // Every second picture has some. Decode order 0 4 2 1 3 8 6 5 7 …
        var shown: [Int64] = []
        for group in 0..<6 {
            for at in [4, 2, 1, 3] {
                let pts = Int64(group * 4 + at)
                shown += feed.takeCaptions(pts % 2 == 0 ? caption(UInt8(pts)) : [], pts: pts).map(\.pts)
            }
        }
        #expect(shown == Array(stride(from: 2, through: 16, by: 2)))
        #expect(feed.takeCaptions(caption(1), pts: .min).isEmpty)
        feed.restart()
        #expect(feed.takeCaptions(caption(1), pts: 1).isEmpty)
    }

    @Test func aSwitchOfTheTVThatBeganBeforeTheLoadIsWaitedFor() {
        let second: UInt64 = 1_000_000_000
        func running(_ start: UInt64?, _ end: UInt64?) -> Bool {
            DisplayCriteriaController.switchMayBeRunning(startedAtNanos: start, endedAtNanos: end, nowNanos: 100 * second)
        }
        #expect(running(99 * second, nil) && running(99 * second, 90 * second))
        #expect(!running(nil, nil) && !running(98 * second, 99 * second) && !running(80 * second, nil))
    }
}
