import Foundation
import CoreMedia
import CoreVideo
import Testing
import VideoToolbox
import os
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A raw live channel's 2160p H.264 decoded through libavcodec's hwaccel fell behind on an A12 Apple TV.
@Suite("Annex-B H.264 feeds the hardware decoder", .timeLimit(.minutes(3)))
struct AnnexBH264FeedTests {
    // x264 High, a grey IDR and a P picture each, at 320x180 and 640x360.
    static let small = units(["6764000cacb202833f3e02d4040405000003000100000300320f142a48", "68ebc3cb22c0"])
    /// Both sets with number 1.
    static let numberOne = units(["6764000c4b36505067e7c044000003000400000300c83c50a658", "684abe3cb22c"])
    static let smallIDR = units(["6588840bfffef6aefcdc54a970eacbdd9a8f97424b97ec4183eb4000629d081faf77cdbbc8a8063c0000ab87958682434a711d5d"])
    static let smallNext = units(["419a3b10affe3840003d20"])
    static let large = units(["6764001eacb201405ff2e02d4040405000000300100000030320f162e480", "68ebc3cb22c0"])
    static let largeIDR = units(["""
        6588840bfffef6aefcdc54a970eacbdd9a8f97424b97ec4183eb400000030000030000403f517bd731896f94800000278008e03441da15d117\
        10811c19e258428748ca00000300000300000300000300000300fd81
        """])
    static let largeNext = units(["419a3b10affe384000000300001b30"])
    /// The same without CABAC, 320x180. The second P picture refers to picture set 1, which comes right before it.
    static let plain = units(["6764000cacb202833f3e0220000003002000000641e28549", "68cbc3cb22c0"])
    static let plainIDR = units(["6588840bf262800199" + String(repeating: "39", count: 18) + "3" + String(repeating: "aeb", count: 110) + "c"])
    static let plainNext = units(["419a3b017e03c6"]), otherSet = units(["6852f0f2c8b0"]), otherNext = units(["419913c219329805780f18"])
    /// Recovery point with `recovery_frame_cnt` 0, and an I slice that is no IDR: how many broadcasts begin a group.
    static let recovery: [UInt8] = [6, 6, 1, 0xC4, 0x80], intra: [UInt8] = [0x61, 0x88, 0x84, 0x55, 0x80]

    static func units(_ hex: [String]) -> [[UInt8]] {
        hex.map { h in stride(from: 0, to: h.count, by: 2).map { UInt8(h.dropFirst($0).prefix(2), radix: 16)! } }
    }
    private static func made() throws -> AnnexBH264Feed {
        try #require(AnnexBH264Feed.make(extradata: AnnexB.joined(small), width: 320, height: 180)).feed
    }

    /// The sample's NAL unit types and whether it brought another format; nil when it was skipped.
    private func take(_ feed: inout AnnexBH264Feed, _ nals: [[UInt8]], pts: Int64 = 0) -> (types: [UInt8], format: AnnexBFormat?)? {
        guard case .sample(let bytes, let format) = AnnexB.joined(nals).withUnsafeBufferPointer({ feed.take($0, pts: pts) }) else { return nil }
        var types: [UInt8] = [], at = 0
        while at + 4 < bytes.count {
            let count = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            types.append(bytes[at + 4] & 0x1F); at += 4 + count
        }
        #expect(at == bytes.count)
        return (types, format)
    }

    @Test func parameterSetsWithStartCodesMakeARecord() throws {
        let made = try #require(AnnexBH264Feed.make(extradata: AnnexB.joined(Self.small), width: 320, height: 180))
        #expect(made.record.first == 1 && VTCapabilityProbe.configRecordCarriesParameterSets(made.record, codecID: AV_CODEC_ID_H264))
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined([Self.small[0]]), width: 320, height: 180) == nil)
        #expect(AnnexBH264Feed.make(extradata: made.record, width: 320, height: 180) == nil)
        var tenBit = Self.small
        tenBit[0][1] = 110
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined(tenBit), width: 320, height: 180) == nil)
    }

    @Test func onlyPicturesAbove1080pLeaveLibavcodec() {
        func picks(_ codecID: AVCodecID, _ width: Int32, _ height: Int32, isLive: Bool = true) -> Bool {
            let sets = codecID == AV_CODEC_ID_H264 ? Self.small : AnnexBHEVCFeedTests.small
            return SoftwarePlaybackHost.annexBSource(extradata: AnnexB.joined(sets), codecID: codecID, width: width, height: height, isLive: isLive) != nil
        }
        #expect(picks(AV_CODEC_ID_H264, 3840, 2160) && !picks(AV_CODEC_ID_H264, 1920, 1080) && !picks(AV_CODEC_ID_H264, 1920, 1088))
        #expect(picks(AV_CODEC_ID_HEVC, 3840, 2160) && picks(AV_CODEC_ID_HEVC, 1920, 1080))
        #expect(!picks(AV_CODEC_ID_MPEG2VIDEO, 3840, 2160) && !picks(AV_CODEC_ID_H264, 3840, 2160, isLive: false))
    }

    @Test func onlySlicesAndMessagesAreInTheSample() throws {
        var feed = try Self.made()
        #expect(take(&feed, [[9, 0x10]] + Self.small + [Self.recovery] + Self.smallIDR + [[12, 0xFF, 0x80]])?.types == [6, 5])
    }

    @Test func aStreamJoinedAnywhereBeginsAtAKeyFrame() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.smallNext) == nil && feed.waitsForKeyFrame)
        #expect(take(&feed, [Self.intra]) == nil, "nothing says that the pictures after it do without the ones before")
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 30)?.types == [6, 1])
        // Shown before it, so they can refer to what was before the join.
        #expect(take(&feed, Self.smallNext, pts: 10) == nil && take(&feed, Self.smallNext, pts: 20) == nil)
        #expect(take(&feed, Self.smallNext, pts: 60) != nil && take(&feed, Self.smallNext, pts: 50) != nil)
        // Within the stream they have what they refer to.
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 90) != nil && take(&feed, Self.smallNext, pts: 80) != nil)
        feed.restart()
        #expect(take(&feed, Self.smallNext, pts: 100) == nil)
        #expect(take(&feed, Self.smallIDR, pts: 130) != nil && take(&feed, Self.smallNext, pts: 120) != nil, "an IDR leaves nothing behind")
    }

    @Test func aClockThatJumpsBackAfterTheJoinDoesNotHoldThePicture() throws {
        var feed = try Self.made()
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 9_000_000) != nil)
        #expect((0..<40).allSatisfy { take(&feed, Self.smallNext, pts: $0) == nil } && feed.waitsForKeyFrame, "they refer to the ones left out")
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 40) != nil && take(&feed, Self.smallNext, pts: 41) != nil)
    }

    @Test func otherParameterSetsAreAnotherFormatOnce() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + Self.smallIDR)?.format == nil)
        let changed = try #require(take(&feed, Self.large + Self.largeIDR)?.format)
        #expect(changed.parameters?.width == 640 && changed.parameters?.height == 360 && changed.record.first == 1)
        #expect(take(&feed, Self.large + Self.large + Self.largeIDR)?.format == nil, "the same sets twice are no change")
        feed.formatWasRefused()
        #expect(take(&feed, Self.largeNext) == nil)
        #expect(take(&feed, Self.large + Self.largeIDR)?.format?.parameters?.width == 640, "a refused format is offered again")
    }

    @Test func pictureSetsCanComeAloneAndInAnyOrder() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + Self.smallIDR)?.format == nil)
        #expect(take(&feed, Self.otherSet) == nil, "sets without a picture are kept for the next one")
        let added = try #require(take(&feed, Self.smallNext)?.format)
        #expect(added.parameters == nil && added.record[5] & 0x1F == 1)
        #expect(added.record.count > (try #require(AnnexBH264Feed.make(extradata: AnnexB.joined(Self.small), width: 320, height: 180)).record.count))
        #expect(take(&feed, [Self.small[0], Self.otherSet[0], Self.small[1]] + Self.smallIDR)?.format == nil, "another order")
        #expect(take(&feed, Self.small + Self.smallIDR)?.format == nil, "one of them left out")
    }

    @Test func aSequenceSetSentAheadWaitsForItsPicture() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + Self.smallIDR) != nil)
        // The size of `large` under the number in use: it holds from the next IDR.
        #expect(take(&feed, [Self.large[0]]) == nil)
        let going = try #require(take(&feed, Self.smallNext))
        #expect(going.format == nil && !feed.waitsForKeyFrame)
        #expect(take(&feed, Self.largeIDR)?.format?.parameters?.width == 640, "the picture set still holds")
    }

    @Test func setsWithNumbersThatDoNotExistAreLeftOut() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + Self.smallIDR) != nil)
        // ue(256) is 00000000 1 00000001, and ue(255) is 00000000 1 00000000.
        #expect(take(&feed, [[0x68, 0x00, 0x80, 0xC0, 0xC0]] + Self.smallNext)?.format == nil)
        #expect(take(&feed, [[0x68, 0x00, 0x80, 0x40, 0xC0]] + Self.smallNext)?.format != nil)
    }

    @Test func anIDRBeforeTheStartInTimeIsAFreshStart() throws {
        var feed = try Self.made()
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 450_000) != nil)
        #expect(take(&feed, Self.smallIDR, pts: 360_000) != nil && take(&feed, Self.smallNext, pts: 361_800) != nil)
        feed.restart()
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 450_000) != nil)
        #expect(take(&feed, [Self.recovery, Self.intra], pts: 360_000) != nil, "an I picture that says so is one too")
        #expect(take(&feed, Self.smallNext, pts: 358_200) == nil && take(&feed, Self.smallNext, pts: 361_800) != nil)
    }

    @Test func aPictureWhoseSetsTheDecoderNeverGotIsHeldBack() throws {
        var feed = try Self.made()
        #expect(take(&feed, Self.small + Self.smallIDR) != nil)
        // Picture set 1 with sequence set 1. The key frame that they came with was lost.
        #expect(take(&feed, Self.numberOne) == nil)
        #expect(take(&feed, Self.otherNext) == nil && feed.waitsForKeyFrame)
        #expect(take(&feed, Self.smallIDR) != nil)
    }

    @Test func aCutOffIDRIsNoKeyFrame() throws {
        var feed = try Self.made()
        #expect(take(&feed, [[0x65]] + Self.smallNext) == nil && feed.waitsForKeyFrame)
    }

    private func isUnsupported(_ feed: inout AnnexBH264Feed, _ nals: [[UInt8]]) -> Bool {
        if case .unsupported = AnnexB.joined(nals).withUnsafeBufferPointer({ feed.take($0, pts: 0) }) { true } else { false }
    }

    @Test func aCutToWhatOnlyLibavcodecShowsEndsTheSession() throws {
        var feed = try Self.made(), tenBit = Self.large
        #expect(take(&feed, Self.small + Self.smallIDR) != nil)
        tenBit[0][1] = 110
        #expect(isUnsupported(&feed, tenBit + Self.largeIDR))
        #expect(take(&feed, Self.largeNext) == nil, "nothing more goes to the old session")
    }

    @Test func highWithoutColourStaysOnLibavcodec() throws {
        // The same set with chroma_format_idc 0: ue(1) is 010 and ue(0) is 1, so all behind it moves by two bits.
        let set = Self.small[0], head = 4
        var bits = set[head...].flatMap { byte in (0..<8).map { byte >> (7 - $0) & 1 } }
        #expect(bits[0] == 1 && Array(bits[1...3]) == [0, 1, 0], "sequence set 0, 4:2:0")
        bits.replaceSubrange(1...3, with: [1])
        bits += [0, 0]
        let grey = Array(set[..<head]) + stride(from: 0, to: bits.count, by: 8).map { at in bits[at..<at + 8].reduce(0) { $0 << 1 | $1 } }
        #expect(H264SPS.isProgressive8Bit420(fromNAL: set) && !H264SPS.isProgressive8Bit420(fromNAL: grey))
        #expect(H264SPS.frameMbsOnly(fromNAL: grey) == true)
    }

    /// Its own sequence set, by its level, so that no other test meets it.
    private static func sets(level: UInt8, _ sets: [[UInt8]] = small) -> [[UInt8]] {
        var own = sets
        own[0][3] = level
        return own
    }

    @Test func aStreamThatMarksNoKeyFramesGoesToLibavcodecTheNextTime() throws {
        let extradata = AnnexB.joined(Self.sets(level: 0x0E))
        var feed = try #require(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180)).feed
        #expect((1..<300).allSatisfy { take(&feed, $0 % 50 == 0 ? [Self.intra] : Self.smallNext) == nil })
        #expect(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180) != nil)
        #expect(isUnsupported(&feed, [Self.intra]))
        #expect(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180) == nil)
    }

    @Test func sceneCutsBeforeTheFirstKeyFrameAreWaitedOut() throws {
        var feed = try Self.made()
        #expect((0..<200).allSatisfy { take(&feed, $0 % 10 == 0 ? [Self.intra] : Self.smallNext) == nil })
        #expect(take(&feed, Self.smallIDR) != nil)
    }

    @Test func aStreamThatWasGivenUpGoesToLibavcodecTheNextTime() throws {
        let extradata = AnnexB.joined(Self.sets(level: 0x14))
        var feed = try #require(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180)).feed
        // After a cut, the next load can open with the sets from before it or with the new ones.
        let after = Self.sets(level: 0x16, Self.large), other = AnnexB.joined(after)
        #expect(take(&feed, after + Self.largeIDR) != nil)
        let refusal = try #require(feed.refusal)
        refusal()
        #expect(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180) == nil)
        #expect(AnnexBH264Feed.make(extradata: other, width: 640, height: 360) == nil)
    }

    @Test func aStreamThatOnlyRefreshesPartsGoesToLibavcodecTheNextTime() throws {
        let own = Self.sets(level: 0x0D, Self.numberOne)
        let extradata = AnnexB.joined(own)
        var feed = try #require(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180)).feed
        #expect(take(&feed, Self.otherNext) == nil)
        // recovery_frame_cnt 11: ue(11) is 0001100.
        #expect(isUnsupported(&feed, [[6, 6, 1, 0x18, 0x80]] + Self.otherNext))
        #expect(AnnexBH264Feed.make(extradata: extradata, width: 320, height: 180) == nil)
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined(Self.small + own), width: 320, height: 180) == nil, "behind another set")
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined(Self.small + Self.numberOne), width: 320, height: 180) != nil)
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined(Self.small), width: 320, height: 180) != nil)
    }

    /// Opens a decoder for 320x180 with `sets`, gives it the pictures, and hands it to `body` before it closes.
    private func decode(_ pictures: [[[UInt8]]], keys: Set<Int>, sets: [[UInt8]], onFrame: @escaping DecodedFrameHandler = { _, _, _ in },
                        prepare: (HardwareVideoDecoder) -> Void = { _ in }, body: (HardwareVideoDecoder) throws -> Void) throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try #require(avformat_new_stream(context, nil)), parameters = try #require(stream.pointee.codecpar)
        parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO; parameters.pointee.codec_id = AV_CODEC_ID_H264
        parameters.pointee.width = 320; parameters.pointee.height = 180
        stream.pointee.time_base = AVRational(num: 1, den: 25)
        #expect(VideoConfigRecord.installExtradata(parameters, AnnexB.joined(sets)))
        let decoder = HardwareVideoDecoder()
        decoder.annexBSource = try #require(AnnexBH264Feed.make(extradata: AnnexB.joined(sets), width: 320, height: 180))
        prepare(decoder)
        try decoder.open(stream: stream, onFrame: onFrame)
        defer { decoder.close() }
        for (i, picture) in pictures.enumerated() {
            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            let p = try #require(packet), data = AnnexB.joined(picture)
            try #require(av_new_packet(p, Int32(data.count)) == 0)
            data.withUnsafeBufferPointer { p.pointee.data.update(from: $0.baseAddress!, count: data.count) }
            p.pointee.pts = Int64(i); p.pointee.dts = Int64(i); p.pointee.flags = keys.contains(i) ? AV_PKT_FLAG_KEY : 0
            decoder.decode(packet: p)
        }
        decoder.flush()
        try body(decoder)
    }

    static let hasHardware = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)

    @Test("the decoder shows the pictures, and those of another size after a cut", .enabled(if: hasHardware))
    func decodesAcrossACut() throws {
        final class Sizes: @unchecked Sendable {
            private let lock = NSLock(); private var list: [Int] = []
            func add(_ width: Int) { lock.withLock { list.append(width) } }
            var all: [Int] { lock.withLock { list } }
        }
        let sizes = Sizes()
        let pictures = [Self.plain + Self.plainIDR, Self.plainNext, Self.otherSet + Self.otherNext, Self.large + Self.largeIDR, Self.largeNext]
        try decode(pictures, keys: [0, 3], sets: Self.plain, onFrame: { buffer, _, _ in sizes.add(CVPixelBufferGetWidth(buffer)) }) {
            #expect(sizes.all == [320, 320, 320, 640, 640] && $0.callbackFailureCount == 0)
        }
    }

    @Test("a cut to 10-bit ends the session once, and the next load takes libavcodec", .enabled(if: hasHardware))
    func aRefusedCutIsToldOnce() throws {
        let sets = Self.sets(level: 0x15, Self.plain), told = OSAllocatedUnfairLock(initialState: 0)
        var tenBit = Self.large
        tenBit[0][1] = 110
        try decode([sets + Self.plainIDR, tenBit + Self.largeIDR, Self.largeNext, tenBit + Self.largeIDR], keys: [0, 1, 3], sets: sets,
                   prepare: { $0.onDecodeStuck = { told.withLock { $0 += 1 } } }) {
            #expect(told.withLock { $0 } == 1 && $0.framesDecoded == 1 && $0.callbackFailureCount == 0)
        }
        #expect(AnnexBH264Feed.make(extradata: AnnexB.joined(sets), width: 320, height: 180) == nil)
    }
}
