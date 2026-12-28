import Foundation
import AetherLibavcodec
import AetherLibavutil

/// `AnnexBFeed` for HEVC. Without it every raw live channel decodes in libavcodec, one frame at a time, which is too slow
/// for 2160p59.94 on an Apple TV.
struct AnnexBHEVCFeed: AnnexBFeed {
    private var sequenceSets: [[UInt8]]
    /// A key frame has to come first. The leading pictures of one that is not an IDR refer to what came before it.
    private var needsKeyFrame = true, skipsLeading = false, sequenceEnded = false
    var captionOrder = CaptionOrder()

    /// Nil when `extradata` has no start codes or no complete parameter sets.
    static func make(extradata: [UInt8], width: Int32, height: Int32) -> (feed: Self, record: [UInt8])? {
        let sets = VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) }
        guard let record = record(of: sets, width: width, height: height) else { return nil }
        return (Self(sequenceSets: sequenceSets(in: sets)), record)
    }

    private init(sequenceSets: [[UInt8]]) { self.sequenceSets = sequenceSets }

    mutating func restart() {
        needsKeyFrame = true; skipsLeading = false; sequenceEnded = false
        captionOrder.clear()
    }

    var waitsForKeyFrame: Bool { needsKeyFrame }
    /// Nil: libavcodec is too slow for the streams this is for.
    var refusal: (@Sendable () -> Void)? { nil }

    mutating func formatWasRefused() { sequenceSets = []; needsKeyFrame = true }

    mutating func take(_ data: UnsafeBufferPointer<UInt8>, pts: Int64) -> AnnexBStep {
        guard let base = data.baseAddress else { return .skip }
        var units: [Range<Int>] = [], sets: [[UInt8]] = [], picture: UInt8?, ends = false
        AnnexB.forEachNALRange(base, count: data.count) { range in
            let type = (base[range.lowerBound] >> 1) & 0x3F
            if Self.endsSequence(type) { ends = true }
            guard range.count > 2 else { return }
            if type < 32, picture == nil { picture = type }
            if Self.isParameterSet(type) { sets.append(Array(data[range])) }
            guard Self.belongsInSample(type) else { return }
            units.append(range)
        }
        guard let picture else { return .skip }
        if Self.isKeyFrame(picture) {
            // Only what refers to an earlier picture is lost with it. An IDR has no such pictures.
            skipsLeading = (needsKeyFrame || sequenceEnded || Self.breaksLink(picture)) && !Self.isIDR(picture)
            needsKeyFrame = false; sequenceEnded = false
        } else if needsKeyFrame || (skipsLeading && Self.isSkippedLeading(picture)) {
            return .skip
        }

        var format: AnnexBFormat?
        // Some encoders send the same set twice in one picture.
        let sequence = Self.sequenceSets(in: sets)
        if !sequence.isEmpty, sequence != sequenceSets, let parameters = AnnexBParameters.read(sets, codecID: AV_CODEC_ID_HEVC),
           let record = Self.record(of: sets, width: parameters.width, height: parameters.height) {
            parameters.withCodecpar { Self.nameHiddenHLG($0, keyFrame: data) }
            sequenceSets = sequence; format = AnnexBFormat(record: record, parameters: parameters)
            // The new session has none of the pictures before either.
            skipsLeading = !Self.isIDR(picture)
        }
        if ends { sequenceEnded = true }
        return .sample(AnnexB.lengthPrefixed(units, of: data), format: format)
    }

    // MARK: - NAL unit types (H.265 table 7-1)

    private static let spsType: UInt8 = 33
    private static func type(_ nal: [UInt8]) -> UInt8 { nal.isEmpty ? 63 : (nal[0] >> 1) & 0x3F }
    private static func sequenceSets(in sets: [[UInt8]]) -> [[UInt8]] {
        sets.filter { type($0) == spsType }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
    private static func isParameterSet(_ type: UInt8) -> Bool { (32...34).contains(type) }
    private static func isKeyFrame(_ type: UInt8) -> Bool { (16...23).contains(type) }
    private static func breaksLink(_ type: UInt8) -> Bool { (16...18).contains(type) }
    private static func endsSequence(_ type: UInt8) -> Bool { type == 36 || type == 37 }
    private static func isIDR(_ type: UInt8) -> Bool { type == 19 || type == 20 }
    private static func isSkippedLeading(_ type: UInt8) -> Bool { type == 8 || type == 9 }
    /// Slices, parameter sets and SEI. Delimiters, filler and Dolby Vision's units (62, 63) are left out.
    private static func belongsInSample(_ type: UInt8) -> Bool { type <= 34 || type == 39 || type == 40 }

    /// False for sets that do not say what colour the picture has, or cannot be read.
    static func namesColor(extradata: [UInt8]) -> Bool {
        let sets = VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) }
        return AnnexBParameters.read(sets, codecID: AV_CODEC_ID_HEVC)?.withCodecpar { ColorDescription(codecpar: $0).isNamed } ?? false
    }

    /// Some broadcasters name HLG only in a message beside the picture. The demuxer looks for it when the stream opens (AE#839).
    private static func nameHiddenHLG(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, keyFrame: UnsafeBufferPointer<UInt8>) {
        guard let base = keyFrame.baseAddress, AlternativeTransferSEI.declaredTransferMayHideHLG(
                codecID: AV_CODEC_ID_HEVC, primaries: codecpar.pointee.color_primaries, transfer: codecpar.pointee.color_trc),
              AlternativeTransferSEI.preferredTransfer(in: base, size: keyFrame.count, codec: .hevc, framing: .annexB)
                == AlternativeTransferSEI.hlgTransfer else { return }
        codecpar.pointee.color_trc = AVCOL_TRC_ARIB_STD_B67
    }

    private static func record(of sets: [[UInt8]], width: Int32, height: Int32) -> [UInt8]? {
        guard Set(sets.map(type)).count == 3 else { return nil }
        return VideoConfigRecord.fromAnnexB(AnnexB.joined(sets), codecID: AV_CODEC_ID_HEVC, width: width, height: height)
    }
}
