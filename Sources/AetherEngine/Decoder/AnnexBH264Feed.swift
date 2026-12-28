import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

/// `AnnexBFeed` for H.264. An A12 Apple TV fell behind on 2160p50 through libavcodec's hwaccel, which decodes one frame
/// at a time and copies each: 182 of about 5,000 pictures came too late.
struct AnnexBH264Feed: AnnexBFeed {
    private struct PictureSet: Equatable { let bytes: [UInt8], sequenceID: Int }
    /// Parameter sets by their own number, so that one that is sent alone or in another order is no other configuration.
    private struct Sets: Equatable {
        var sequence: [Int: [UInt8]] = [:], picture: [Int: PictureSet] = [:]

        mutating func merge(_ units: [[UInt8]]) {
            for unit in units {
                var bits = H264SPS.BitReader(H264SPS.unescape(Array(unit.dropFirst().prefix(16))))
                if AnnexBH264Feed.type(unit) == spsType {
                    guard bits.skip(24), let id = bits.ue(), id < 32 else { continue }
                    sequence[id] = unit
                } else {
                    guard let id = bits.ue(), id < 256, let sequenceID = bits.ue(), sequenceID < 32 else { continue }
                    picture[id] = PictureSet(bytes: unit, sequenceID: sequenceID)
                }
            }
        }
        /// The sequence set that a picture refers to, with all picture sets that belong to it. Others are of a stream before
        /// a cut, or sent ahead.
        func used(by pictureSet: Int) -> Sets? {
            guard let id = picture[pictureSet]?.sequenceID, let unit = sequence[id] else { return nil }
            return Sets(sequence: [id: unit], picture: picture.filter { $0.value.sequenceID == id })
        }
        var units: [[UInt8]] { sequence.keys.sorted().compactMap { sequence[$0] } + picture.keys.sorted().compactMap { picture[$0]?.bytes } }
    }

    /// What the stream has sent, and what the decoder has.
    private var sets: Sets, active: Sets
    private var needsKeyFrame = true
    /// When the picture that decoding began with is shown. Those shown before it can refer to pictures the decoder never got.
    private var beganAt: Int64?
    /// More than a picture has in front of it, for a clock that jumps back right there.
    private static let leadingLimit = 16
    private var leadingSkipped = 0
    /// I pictures with nothing that says decoding can begin there. libavcodec begins at one all the same. They can also be
    /// scene cuts in a stream that does mark its key frames, so that gets this many pictures to send one.
    static let unmarkedLimit = 3, unmarkedPatience = 300
    private var unmarked = 0, heldBack = 0
    var captionOrder = CaptionOrder()

    /// Sequence sets of streams that this decoder gave up, the newest last. The next load of one goes to libavcodec, or it
    /// would come back here and end again. A live address is new each time, so the sets have to tell the stream. Another
    /// channel with the same ones then only decodes as it did before.
    private static let refused = OSAllocatedUnfairLock(initialState: [[UInt8]]())
    static let refusedLimit = 64
    private static func refuse(_ sequences: [[UInt8]]) {
        refused.withLock {
            $0.removeAll(where: sequences.contains)
            $0 = Array(($0 + sequences).suffix(refusedLimit))
        }
    }
    /// What the stream opened with and what it has now: after a cut, the next load can open with either.
    var refusal: (@Sendable () -> Void)? {
        let sequences = opened + active.sequence.values.filter { !opened.contains($0) }
        return { Self.refuse(sequences) }
    }
    private let opened: [[UInt8]]

    /// libavcodec keeps up with 1080p.
    static func isWorthIt(width: Int32, height: Int32) -> Bool { Int(width) * Int(height) > 1920 * 1088 }

    /// Nil when `extradata` has no start codes, no complete parameter sets, or describes more than progressive 8-bit 4:2:0.
    static func make(extradata: [UInt8], width: Int32, height: Int32) -> (feed: Self, record: [UInt8])? {
        guard VideoConfigRecord.isAnnexB(extradata) else { return nil }
        var sent = Sets()
        sent.merge(VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) })
        // Any of them can be the one the pictures use. One that this decoder gives up must not bring the next load back here.
        let sequences = Array(sent.sequence.values)
        guard let first = sent.picture.keys.min(), let sets = sent.used(by: first), sequences.allSatisfy(isPlain),
              refused.withLock({ !$0.contains(where: sequences.contains) }),
              let record = record(of: sets, width: width, height: height) else { return nil }
        return (Self(sets: sent, active: sets, opened: sequences), record)
    }

    private init(sets: Sets, active: Sets, opened: [[UInt8]]) { self.sets = sets; self.active = active; self.opened = opened }

    mutating func restart() { needsKeyFrame = true; beganAt = nil; unmarked = 0; heldBack = 0; captionOrder.clear() }
    var waitsForKeyFrame: Bool { needsKeyFrame }
    mutating func formatWasRefused() { active = Sets(); needsKeyFrame = true }

    mutating func take(_ data: UnsafeBufferPointer<UInt8>, pts: Int64) -> AnnexBStep {
        guard let base = data.baseAddress else { return .skip }
        var units: [Range<Int>] = [], found: [[UInt8]] = [], isIDR = false, pictureSet: Int?
        AnnexB.forEachNALRange(base, count: data.count) { range in
            let type = data[range.lowerBound] & 0x1F
            guard range.count > 1 else { return }
            if Self.isParameterSet(type) { found.append(Array(data[range])) }
            if type == 1 || type == 5, pictureSet == nil { pictureSet = Self.pictureSetID(ofSlice: data[range]) }
            if type == 5 { isIDR = true }
            // Slices and SEI. The parameter sets are in the format, where the decoder looks for them.
            if type == 1 || type == 5 || type == 6 { units.append(range) }
        }
        if !found.isEmpty { sets.merge(found) }
        guard let pictureSet else { return .skip }
        guard let used = sets.used(by: pictureSet), let sequence = used.sequence.values.first else { needsKeyFrame = true; return .skip }
        let begins = !isIDR && (needsKeyFrame || beganAt != nil || used.sequence != active.sequence) ? H264SPS.pictureStart(fromAnnexB: data) : nil
        let isEntry = isIDR || begins?.isEntry == true
        // The picture that these sets came with was lost, or the stream was cut to one that this decoder cannot begin.
        // Without either of the two, they were only sent ahead.
        if used.sequence != active.sequence, !isEntry, active.picture[pictureSet] == nil || begins?.recoveryFrames != nil { needsKeyFrame = true }
        // What follows is held back until the session has ended.
        if isEntry || needsKeyFrame { guard Self.isPlain(sequence) else { needsKeyFrame = true; return .unsupported } }
        if needsKeyFrame {
            guard isEntry else {
                heldBack += 1
                if begins?.isIntra == true, begins?.recoveryFrames == nil { unmarked += 1 }
                guard begins?.recoveryFrames ?? 0 > 0 || (unmarked >= Self.unmarkedLimit && heldBack >= Self.unmarkedPatience) else { return .skip }
                // It can be another one than the stream opened with.
                Self.refuse([sequence])
                return .unsupported
            }
            needsKeyFrame = false; begin(isIDR: isIDR, pts: pts)
        } else if isIDR {
            beganAt = nil
        } else if let start = beganAt, pts != .min {
            // Only the pictures right after it in the stream are shown before it.
            if pts >= start {
                beganAt = nil
            } else if isEntry {
                begin(isIDR: false, pts: pts)
            } else {
                leadingSkipped += 1
                // The clock jumped back. The pictures from here on refer to the ones that were left out.
                if leadingSkipped > Self.leadingLimit { needsKeyFrame = true; beganAt = nil }
                return .skip
            }
        }
        let sample = AnnexB.lengthPrefixed(units, of: data)
        // A sequence set can be sent ahead. It holds from a picture that needs none before it.
        guard used != active, used.sequence == active.sequence || isEntry else { return .sample(sample, format: nil) }

        var parameters: AnnexBParameters?
        if used.sequence != active.sequence {
            parameters = AnnexBParameters.read(used.units, codecID: AV_CODEC_ID_H264, picture: data)
            guard parameters != nil else { needsKeyFrame = true; return .skip }
            // The new session has none of the pictures before.
            begin(isIDR: isIDR, pts: pts)
        }
        guard let record = Self.record(of: used, width: parameters?.width ?? 0, height: parameters?.height ?? 0) else { needsKeyFrame = true; return .skip }
        active = used
        return .sample(sample, format: AnnexBFormat(record: record, parameters: parameters))
    }

    private mutating func begin(isIDR: Bool, pts: Int64) { leadingSkipped = 0; unmarked = 0; heldBack = 0; beganAt = isIDR || pts == .min ? nil : pts }

    // MARK: - NAL unit types (H.264 table 7-1)

    private static let spsType: UInt8 = 7
    private static func type(_ nal: [UInt8]) -> UInt8 { nal.isEmpty ? 0 : nal[0] & 0x1F }
    private static func isParameterSet(_ type: UInt8) -> Bool { type == 7 || type == 8 }

    /// `pic_parameter_set_id`, behind `first_mb_in_slice` and `slice_type`.
    private static func pictureSetID(ofSlice slice: Slice<UnsafeBufferPointer<UInt8>>) -> Int? {
        var bits = H264SPS.BitReader(H264SPS.unescape(Array(slice.dropFirst().prefix(16))))
        guard bits.ue() != nil, bits.ue() != nil else { return nil }
        return bits.ue()
    }

    /// Frames only, in 8-bit 4:2:0: Baseline, Main or High. High can also be without colour.
    private static func isPlain(_ sps: [UInt8]) -> Bool {
        sps.count > 3 && [66, 77, 100].contains(sps[1]) && H264SPS.isProgressive8Bit420(fromNAL: sps)
    }

    private static func record(of sets: Sets, width: Int32, height: Int32) -> [UInt8]? {
        VideoConfigRecord.fromAnnexB(AnnexB.joined(sets.units), codecID: AV_CODEC_ID_H264, width: width, height: height)
    }
}
