import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Turns the video of a transport stream, which has start codes and its parameter sets in the picture data, into samples
/// and a configuration record for `HardwareVideoDecoder`. One for each codec: `AnnexBHEVCFeed` and `AnnexBH264Feed`.
protocol AnnexBFeed {
    /// Everything is held back until a key frame comes. A stream that never sends one shows nothing.
    var waitsForKeyFrame: Bool { get }
    var captionOrder: CaptionOrder { get set }
    /// After a flush or a new session, which both forget the pictures before.
    mutating func restart()
    /// The decoder did not take the last format, so the parameter sets are to be offered again.
    mutating func formatWasRefused()
    /// `pts` is when the picture is shown, `Int64.min` when that is not known.
    mutating func take(_ data: UnsafeBufferPointer<UInt8>, pts: Int64) -> AnnexBStep
    /// Asked for when a stream opens and when its format changes, and called when the decoder gives that stream up.
    /// The next load of it then takes libavcodec.
    var refusal: (@Sendable () -> Void)? { get }
}

enum AnnexBStep {
    /// Nothing the decoder can use: it has no key frame yet, or the picture refers to one it never got.
    case skip
    /// `format` is set when the parameter sets changed, and describes this sample and the ones after it.
    case sample([UInt8], format: AnnexBFormat?)
    /// The stream needs libavcodec. The session ends, and `refusal` sends the next load there.
    case unsupported
}

/// `parameters` is nil when the pictures stay as they are, and only what describes their coding changed.
struct AnnexBFormat { let record: [UInt8], parameters: AnnexBParameters? }

final class AnnexBParameters {
    private let codecpar: UnsafeMutablePointer<AVCodecParameters> = avcodec_parameters_alloc()
    var width: Int32 { withCodecpar { $0.pointee.width } }
    var height: Int32 { withCodecpar { $0.pointee.height } }
    /// The pointer lives as long as this object, which Swift may release right after its last use.
    func withCodecpar<T>(_ body: (UnsafeMutablePointer<AVCodecParameters>) -> T) -> T { withExtendedLifetime(self) { body(codecpar) } }
    deinit { var p: UnsafeMutablePointer<AVCodecParameters>? = codecpar; avcodec_parameters_free(&p) }

    /// What the parameter sets say of the picture (size, colour, aspect), read by libavcodec as it did before for these streams.
    /// Its H.264 decoder tells only once it has a picture that uses them.
    static func read(_ sets: [[UInt8]], codecID: AVCodecID, picture: UnsafeBufferPointer<UInt8>? = nil) -> AnnexBParameters? {
        guard let codec = avcodec_find_decoder(codecID) else { return nil }
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        let bytes = AnnexB.joined(sets), padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let context, let extradata = av_mallocz(bytes.count + padding)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bytes.withUnsafeBufferPointer { extradata.update(from: $0.baseAddress!, count: bytes.count) }
        context.pointee.extradata = extradata; context.pointee.extradata_size = Int32(bytes.count)
        context.pointee.thread_count = 1
        let parameters = AnnexBParameters()
        if picture != nil { context.pointee.max_pixels = FFmpegDecoderContext.maxVideoPixels }
        guard avcodec_open2(context, codec, nil) >= 0 else { return nil }
        if let picture, let start = picture.baseAddress {
            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            guard let packet, av_new_packet(packet, Int32(picture.count)) >= 0 else { return nil }
            packet.pointee.data.update(from: start, count: picture.count)
            guard avcodec_send_packet(context, packet) >= 0 else { return nil }
        }
        guard parameters.withCodecpar({ avcodec_parameters_from_context($0, context) }) >= 0,
              (16...8192).contains(parameters.width), (16...8192).contains(parameters.height) else { return nil }
        return parameters
    }
}

extension AnnexB {
    static func joined(_ units: [[UInt8]]) -> [UInt8] { units.flatMap { [0, 0, 0, 1] + $0 } }

    /// The units with their length in front, as a decoder that is not fed start codes takes them.
    static func lengthPrefixed(_ units: [Range<Int>], of data: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        var sample: [UInt8] = []
        sample.reserveCapacity(units.reduce(0) { $0 + 4 + $1.count })
        for unit in units {
            let count = unit.count
            sample.append(contentsOf: [UInt8(count >> 24 & 0xFF), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
            sample.append(contentsOf: data[unit])
        }
        return sample
    }
}

/// Captions come with the pictures in decode order. They are given in the order they are shown, to be called for
/// each picture. The decode time cannot say when: the packets kept for rewind carry the presentation time in its place.
struct CaptionOrder {
    typealias Group = (triplets: [CCDataParser.CCTriplet], pts: Int64)
    /// More pictures than an encoder shows out of the order it sends them in.
    static let depth = 8
    /// One for each picture, by the time it is shown.
    private var waiting: [Group] = []

    mutating func take(_ triplets: [CCDataParser.CCTriplet], pts: Int64) -> [Group] {
        guard pts != .min else { return [] }
        waiting.insert((triplets, pts), at: waiting.firstIndex { $0.pts > pts } ?? waiting.count)
        guard waiting.count > Self.depth else { return [] }
        let first = waiting.removeFirst()
        return first.triplets.isEmpty ? [] : [first]
    }

    /// The last pictures', which no later picture pushes out.
    mutating func drain() -> [Group] {
        defer { clear() }
        return waiting.filter { !$0.triplets.isEmpty }
    }

    mutating func clear() { waiting.removeAll(keepingCapacity: true) }
}
