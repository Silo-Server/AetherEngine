import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Turns the HEVC of a transport stream, which has start codes and its parameter sets in the picture data, into
/// samples and an `hvcC` for `HardwareVideoDecoder`. Without it every raw live channel decodes in libavcodec, one
/// frame at a time, which is too slow for 2160p59.94 on an Apple TV.
struct AnnexBHEVCFeed {
    enum Step {
        /// Nothing the decoder can use: it has no key frame yet, or the picture refers to one it never got.
        case skip
        /// `format` is set when the parameter sets changed, and describes this sample and the ones after it.
        case sample([UInt8], format: Format?)
    }

    struct Format { let record: [UInt8], parameters: Parameters }

    final class Parameters {
        private let codecpar: UnsafeMutablePointer<AVCodecParameters> = avcodec_parameters_alloc()
        var width: Int32 { withCodecpar { $0.pointee.width } }
        var height: Int32 { withCodecpar { $0.pointee.height } }
        /// The pointer lives as long as this object, which Swift may release right after its last use.
        func withCodecpar<T>(_ body: (UnsafeMutablePointer<AVCodecParameters>) -> T) -> T { withExtendedLifetime(self) { body(codecpar) } }
        deinit { var p: UnsafeMutablePointer<AVCodecParameters>? = codecpar; avcodec_parameters_free(&p) }
    }

    typealias Captions = (triplets: [CCDataParser.CCTriplet], pts: Int64)

    private var sequenceSets: [[UInt8]]
    /// A key frame has to come first. The leading pictures of one that is not an IDR refer to what came before it.
    private var needsKeyFrame = true, skipsLeading = false, sequenceEnded = false
    /// One for each picture, by the time it is shown.
    private var captions: [Captions] = []
    /// More pictures than an encoder shows out of the order it sends them in.
    static let captionReorder = 8

    /// Nil when `extradata` has no start codes or no complete parameter sets.
    static func make(extradata: [UInt8], width: Int32, height: Int32) -> (feed: Self, record: [UInt8])? {
        let sets = VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) }
        guard let record = record(of: sets, width: width, height: height) else { return nil }
        return (Self(sequenceSets: sequenceSets(in: sets)), record)
    }

    private init(sequenceSets: [[UInt8]]) { self.sequenceSets = sequenceSets }

    /// After a flush or a new session, which both forget the pictures before.
    mutating func restart() {
        needsKeyFrame = true; skipsLeading = false; sequenceEnded = false
        captions.removeAll(keepingCapacity: true)
    }

    /// Everything is held back until a key frame comes. A stream that never sends one shows nothing.
    var waitsForKeyFrame: Bool { needsKeyFrame }

    /// The decoder did not take the last format, so the parameter sets are to be offered again.
    mutating func formatWasRefused() { sequenceSets = []; needsKeyFrame = true }

    mutating func take(_ data: UnsafeBufferPointer<UInt8>) -> Step {
        guard let base = data.baseAddress else { return .skip }
        var units: [Range<Int>] = [], sets: [[UInt8]] = [], picture: UInt8?, total = 0, ends = false
        AnnexB.forEachNALRange(base, count: data.count) { range in
            let type = (base[range.lowerBound] >> 1) & 0x3F
            if Self.endsSequence(type) { ends = true }
            guard range.count > 2 else { return }
            if type < 32, picture == nil { picture = type }
            if Self.isParameterSet(type) { sets.append(Array(data[range])) }
            guard Self.belongsInSample(type) else { return }
            units.append(range); total += 4 + range.count
        }
        guard let picture else { return .skip }
        if Self.isKeyFrame(picture) {
            // Only what refers to an earlier picture is lost with it. An IDR has no such pictures.
            skipsLeading = (needsKeyFrame || sequenceEnded || Self.breaksLink(picture)) && !Self.isIDR(picture)
            needsKeyFrame = false; sequenceEnded = false
        } else if needsKeyFrame || (skipsLeading && Self.isSkippedLeading(picture)) {
            return .skip
        }

        var format: Format?
        // Some encoders send the same set twice in one picture.
        let sequence = Self.sequenceSets(in: sets)
        if !sequence.isEmpty, sequence != sequenceSets, let parameters = Self.parameters(of: sets),
           let record = Self.record(of: sets, width: parameters.width, height: parameters.height) {
            parameters.withCodecpar { Self.nameHiddenHLG($0, keyFrame: data) }
            sequenceSets = sequence; format = Format(record: record, parameters: parameters)
            // The new session has none of the pictures before either.
            skipsLeading = !Self.isIDR(picture)
        }
        if ends { sequenceEnded = true }
        var sample: [UInt8] = []
        sample.reserveCapacity(total)
        for unit in units {
            let count = unit.count
            sample.append(contentsOf: [UInt8(count >> 24 & 0xFF), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
            sample.append(contentsOf: data[unit])
        }
        return .sample(sample, format: format)
    }

    /// Captions come with the pictures in decode order. They are given in the order they are shown, to be called for
    /// each picture. The decode time cannot say when: the packets kept for rewind carry the presentation time in its place.
    mutating func takeCaptions(_ triplets: [CCDataParser.CCTriplet], pts: Int64) -> [Captions] {
        guard pts != .min else { return [] }
        captions.insert((triplets, pts), at: captions.firstIndex { $0.pts > pts } ?? captions.count)
        guard captions.count > Self.captionReorder else { return [] }
        let first = captions.removeFirst()
        return first.triplets.isEmpty ? [] : [first]
    }

    /// The last pictures', which no later picture pushes out.
    mutating func drainCaptions() -> [Captions] {
        defer { captions.removeAll(keepingCapacity: true) }
        return captions.filter { !$0.triplets.isEmpty }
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

    /// What the parameter sets say of the picture (size, colour, aspect), read by libavcodec as it did before for these streams.
    private static func parameters(of sets: [[UInt8]]) -> Parameters? {
        guard let codec = avcodec_find_decoder(AV_CODEC_ID_HEVC) else { return nil }
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        let bytes = annexB(sets), padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let context, let extradata = av_mallocz(bytes.count + padding)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bytes.withUnsafeBufferPointer { extradata.update(from: $0.baseAddress!, count: bytes.count) }
        context.pointee.extradata = extradata; context.pointee.extradata_size = Int32(bytes.count)
        context.pointee.thread_count = 1
        let parameters = Parameters()
        guard avcodec_open2(context, codec, nil) >= 0, parameters.withCodecpar({ avcodec_parameters_from_context($0, context) }) >= 0,
              (16...8192).contains(parameters.width), (16...8192).contains(parameters.height) else { return nil }
        return parameters
    }

    /// False for sets that do not say what colour the picture has, or cannot be read.
    static func namesColor(extradata: [UInt8]) -> Bool {
        let sets = VideoConfigRecord.splitAnnexBNALs(extradata).filter { isParameterSet(type($0)) }
        return parameters(of: sets)?.withCodecpar { ColorDescription(codecpar: $0).isNamed } ?? false
    }

    /// Some broadcasters name HLG only in a message beside the picture. The demuxer looks for it when the stream opens (AE#839).
    private static func nameHiddenHLG(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, keyFrame: UnsafeBufferPointer<UInt8>) {
        guard let base = keyFrame.baseAddress, AlternativeTransferSEI.declaredTransferMayHideHLG(
                codecID: AV_CODEC_ID_HEVC, primaries: codecpar.pointee.color_primaries, transfer: codecpar.pointee.color_trc),
              AlternativeTransferSEI.preferredTransfer(in: base, size: keyFrame.count, codec: .hevc, framing: .annexB)
                == AlternativeTransferSEI.hlgTransfer else { return }
        codecpar.pointee.color_trc = AVCOL_TRC_ARIB_STD_B67
    }

    private static func annexB(_ sets: [[UInt8]]) -> [UInt8] { sets.flatMap { [0, 0, 0, 1] + $0 } }

    private static func record(of sets: [[UInt8]], width: Int32, height: Int32) -> [UInt8]? {
        guard Set(sets.map(type)).count == 3 else { return nil }
        return VideoConfigRecord.fromAnnexB(annexB(sets), codecID: AV_CODEC_ID_HEVC, width: width, height: height)
    }
}
