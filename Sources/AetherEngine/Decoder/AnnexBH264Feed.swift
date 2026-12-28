import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

/// `AnnexBFeed` for H.264. An A12 Apple TV fell behind on 2160p50 through libavcodec's hwaccel, which decodes one frame
/// at a time and copies each: 182 of about 5,000 pictures came too late.
struct AnnexBH264Feed: AnnexBFeed {
    /// Parameter sets by their own number, so that one that is sent alone or in another order is no other configuration.
    private struct Sets: Equatable {
        var sequence: [Int: [UInt8]] = [:], picture: [Int: [UInt8]] = [:]

        /// A new sequence set belongs to another encoder's stream, whose picture sets come with it or after it.
        mutating func merge(_ units: [[UInt8]]) {
            var found = Sets()
            for unit in units {
                guard let id = AnnexBH264Feed.id(of: unit) else { continue }
                if AnnexBH264Feed.type(unit) == spsType { found.sequence[id] = unit } else { found.picture[id] = unit }
            }
            if found.sequence.contains(where: { sequence[$0.key] != $0.value }) { self = found } else { picture.merge(found.picture) { $1 } }
        }
        var units: [[UInt8]] { [sequence, picture].flatMap { sets in sets.keys.sorted().compactMap { sets[$0] } } }
        var isComplete: Bool { !sequence.isEmpty && !picture.isEmpty }
        var isPlain: Bool { sequence.values.allSatisfy(AnnexBH264Feed.isPlain) }
    }

    /// What the stream has sent, and what the decoder has.
    private var sets: Sets, active: Sets
    private var needsKeyFrame = true
    /// When the picture that decoding began with is shown. Those shown before it can refer to pictures the decoder never got.
    private var beganAt: Int64?
    /// More than a picture has in front of it, for a clock that jumps back right there.
    private static let leadingLimit = 16
    private var leadingSkipped = 0
    var captionOrder = CaptionOrder()

    /// Sequence sets of streams that refresh a part of each picture and never send a whole one to begin with. Only
    /// libavcodec can join those, so the next load of one goes there.
    private static let gradual = OSAllocatedUnfairLock(initialState: Set<[UInt8]>())

    /// libavcodec keeps up with 1080p.
    static func isWorthIt(width: Int32, height: Int32) -> Bool { Int(width) * Int(height) > 1920 * 1088 }

    /// Nil when `extradata` has no start codes, no complete parameter sets, or describes more than progressive 8-bit 4:2:0.
    static func make(extradata: [UInt8], width: Int32, height: Int32) -> (feed: Self, record: [UInt8])? {
        guard VideoConfigRecord.isAnnexB(extradata) else { return nil }
        var sets = Sets()
        sets.merge(VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) })
        let sequences = Array(sets.sequence.values)
        guard sets.isComplete, sets.isPlain, gradual.withLock({ $0.isDisjoint(with: sequences) }),
              let record = record(of: sets, width: width, height: height) else { return nil }
        return (Self(sets: sets, active: sets), record)
    }

    mutating func restart() { needsKeyFrame = true; beganAt = nil; captionOrder.clear() }
    var waitsForKeyFrame: Bool { needsKeyFrame }
    mutating func formatWasRefused() { active = Sets(); needsKeyFrame = true }

    mutating func take(_ data: UnsafeBufferPointer<UInt8>, pts: Int64) -> AnnexBStep {
        guard let base = data.baseAddress else { return .skip }
        var units: [Range<Int>] = [], found: [[UInt8]] = [], hasPicture = false, isIDR = false
        AnnexB.forEachNALRange(base, count: data.count) { range in
            let type = data[range.lowerBound] & 0x1F
            guard range.count > 1 else { return }
            if Self.isParameterSet(type) { found.append(Array(data[range])) }
            if type == 1 || type == 5 { hasPicture = true }
            if type == 5 { isIDR = true }
            // Slices and SEI. The parameter sets are in the format, where the decoder looks for them.
            if type == 1 || type == 5 || type == 6 { units.append(range) }
        }
        if !found.isEmpty { sets.merge(found) }
        guard hasPicture else { return .skip }
        guard sets.isPlain else { return .unsupported }
        // Another sequence begins with a picture that needs none before it.
        if sets.sequence != active.sequence || !sets.isComplete { needsKeyFrame = true }
        if needsKeyFrame {
            guard sets.isComplete else { return .skip }
            guard isIDR || H264SPS.isRandomAccessEntry(fromAnnexB: data) else {
                guard H264SPS.beginsGradualRefresh(fromAnnexB: data) else { return .skip }
                let sequences = Array(sets.sequence.values)
                Self.gradual.withLock { $0.formUnion(sequences) }
                return .unsupported
            }
            needsKeyFrame = false; leadingSkipped = 0; beganAt = isIDR || pts == .min ? nil : pts
        } else if isIDR {
            beganAt = nil
        } else if let start = beganAt, pts != .min {
            // Only the pictures right after it in the stream are shown before it.
            if pts < start, leadingSkipped < Self.leadingLimit { leadingSkipped += 1; return .skip }
            beganAt = nil
        }
        guard sets != active else { return .sample(AnnexB.lengthPrefixed(units, of: data), format: nil) }

        var parameters: AnnexBParameters?, size: (width: Int32, height: Int32) = (0, 0)
        if sets.sequence != active.sequence {
            parameters = AnnexBParameters.read(sets.units, codecID: AV_CODEC_ID_H264, picture: data)
            guard let parameters else { needsKeyFrame = true; return .skip }
            size = (parameters.width, parameters.height)
        }
        guard let record = Self.record(of: sets, width: size.width, height: size.height) else { needsKeyFrame = true; return .skip }
        active = sets
        return .sample(AnnexB.lengthPrefixed(units, of: data), format: AnnexBFormat(record: record, parameters: parameters))
    }

    // MARK: - NAL unit types (H.264 table 7-1)

    private static let spsType: UInt8 = 7
    private static func type(_ nal: [UInt8]) -> UInt8 { nal.isEmpty ? 0 : nal[0] & 0x1F }
    private static func isParameterSet(_ type: UInt8) -> Bool { type == 7 || type == 8 }

    /// `seq_parameter_set_id` or `pic_parameter_set_id`.
    private static func id(of set: [UInt8]) -> Int? {
        var bits = H264SPS.BitReader(H264SPS.unescape(Array(set.dropFirst().prefix(12))))
        if type(set) == spsType, !bits.skip(24) { return nil }
        return bits.ue()
    }

    /// Frames only, and a profile that has nothing but 8-bit 4:2:0: Baseline, Main, Extended or High.
    private static func isPlain(_ sps: [UInt8]) -> Bool {
        sps.count > 3 && [66, 77, 88, 100].contains(sps[1]) && H264SPS.frameMbsOnly(fromNAL: sps) == true
    }

    private static func record(of sets: Sets, width: Int32, height: Int32) -> [UInt8]? {
        VideoConfigRecord.fromAnnexB(AnnexB.joined(sets.units), codecID: AV_CODEC_ID_H264, width: width, height: height)
    }
}
