import Foundation
import CoreMedia
import CoreVideo
import Testing
import VideoToolbox
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// What `HardwareVideoDecoder` does with a stream that has start codes, when the stream or the decoder does not go on as it began.
@Suite("Hardware decoding of HEVC with start codes", .serialized, .timeLimit(.minutes(3)))
struct AnnexBHEVCDecodingTests {
    // x265, two grey frames each: 320x180 8-bit BT.709, and 640x360 10-bit PQ.
    private static let sdr = bytes("""
        0000000140010c01ffff01600000030090000003000003003c9280900000000142010101600000030090000003000003003ca00a080b9f
        7964a924caf016a020202080000003008000000f04000000014401c172b462400000012801af08593620f92a5cf3655ff4353584640b62
        c2a90dc806e8e748584093000003005b00003200000300000300001950000000010201d0097e10c610b69cfa9dfef40c574994e82080
        """)
    private static let hdr = bytes("""
        0000000140010c01ffff02200000030090000003000003003f9280900000000142010102200000030090000003000003003fa005020169
        36592a4932bc05a848804820000003002000000303c1000000014401c172b462400000012801af084c59b58c5cf92a5cf3655ff4353584
        640b617666000003019fa90dc806e8e74800000300000d48930f34e0000003000003001010870000030000030000030020e00000030000
        0300000300092800000300000300000300000300000300000300000300000300de80000000010201d0097e10c61099badb80fa9d167af4
        0c55b01dd0d3620193c30022200000c9800005f4
        """)
    /// 640x360 10-bit BT.2020 that names no HDR transfer in its parameter sets, as some HLG broadcasts do.
    private static let bt2020 = bytes("""
        0000000140010c01ffff02200000030090000003000003003f9598090000000142010102200000030090000003000003003fa005020169
        365959a4932bc05a848704820000030002000003003c10000000014401c172b462400000012801af084c59358c5cf929e39b2affa1a9ac
        23205b0bb33000000cf8a90dc806e8e74800000300000d48930f34e0000003000003001010870000030000030000030020e00000030000
        0300000300092800000300000300000300000300000300000300000300000300de80
        """)
    private static let sdrKeySize = 140, hdrKeySize = 200

    private static func bytes(_ hex: String) -> [UInt8] {
        let digits = hex.filter(\.isHexDigit)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits.dropFirst($0).prefix(2), radix: 16)! }
    }

    private final class Frames: @unchecked Sendable {
        struct Frame { let width: Int, format: OSType, transfer: String? }
        private let lock = NSLock()
        private var list: [Frame] = [], calls = 0
        func add(_ buffer: CVPixelBuffer) {
            let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
            lock.withLock { list.append(Frame(width: CVPixelBufferGetWidth(buffer), format: CVPixelBufferGetPixelFormatType(buffer), transfer: transfer)) }
        }
        func call() { lock.withLock { calls += 1 } }
        var all: [Frame] { lock.withLock { list } }
        var callCount: Int { lock.withLock { calls } }
    }

    private func decode(_ data: [UInt8], key: Bool, pts: Int64, by decoder: HardwareVideoDecoder, epoch: UInt64? = nil) throws {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try #require(packet)
        try #require(av_new_packet(p, Int32(data.count)) == 0)
        data.withUnsafeBufferPointer { p.pointee.data.update(from: $0.baseAddress!, count: data.count) }
        p.pointee.pts = pts; p.pointee.dts = pts; p.pointee.flags = key ? AV_PKT_FLAG_KEY : 0
        decoder.decode(packet: p, epoch: epoch)
    }

    private func opened(_ body: (HardwareVideoDecoder, Frames) throws -> Void) throws {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try #require(avformat_new_stream(context, nil)), parameters = try #require(stream.pointee.codecpar)
        parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO; parameters.pointee.codec_id = AV_CODEC_ID_HEVC
        parameters.pointee.width = 320; parameters.pointee.height = 180
        parameters.pointee.color_trc = AVCOL_TRC_BT709; parameters.pointee.color_primaries = AVCOL_PRI_BT709
        parameters.pointee.color_space = AVCOL_SPC_BT709
        stream.pointee.time_base = AVRational(num: 1, den: 30)
        let key = Array(Self.sdr.prefix(Self.sdrKeySize))
        #expect(VideoConfigRecord.installExtradata(parameters, key))
        let decoder = HardwareVideoDecoder(), frames = Frames()
        decoder.annexBSource = AnnexBHEVCFeed.make(extradata: key, width: 320, height: 180)
        #expect(decoder.annexBSource != nil)
        try decoder.open(stream: stream) { buffer, _, _ in frames.add(buffer) }
        defer { decoder.close() }
        try body(decoder, frames)
    }

    static let hasHardware = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)

    @Test("a cut from SDR to HDR changes the size, the depth and the colour of the frames", .enabled(if: hasHardware))
    func cutToAnotherFormat() throws {
        try opened { decoder, frames in
            try decode(Array(Self.sdr.prefix(Self.sdrKeySize)), key: true, pts: 0, by: decoder)
            try decode(Array(Self.sdr.dropFirst(Self.sdrKeySize)), key: false, pts: 1, by: decoder)
            try decode(Array(Self.hdr.prefix(Self.hdrKeySize)), key: true, pts: 2, by: decoder)
            try decode(Array(Self.hdr.dropFirst(Self.hdrKeySize)), key: false, pts: 3, by: decoder)
            decoder.flush()
            let all = frames.all
            #expect(all.map(\.width) == [320, 320, 640, 640])
            #expect(all.map(\.format) == [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                          kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
            #expect(all.last?.transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            #expect(all.first?.transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        }
    }

    /// AE#839, for a picture that comes later than the first.
    @Test("a cut to HLG that only a message beside the picture names is shown as HLG", .enabled(if: hasHardware))
    func cutToHiddenHLG() throws {
        try opened { decoder, frames in
            let slice = try #require(Self.bt2020.indices.dropLast(5).first { Array(Self.bt2020[$0..<$0 + 5]) == [0, 0, 1, 0x28, 1] })
            let message: [UInt8] = [0, 0, 1, 0x4E, 0x01, 0x93, 0x01, 0x12, 0x80]
            try decode(Array(Self.sdr.prefix(Self.sdrKeySize)), key: true, pts: 0, by: decoder)
            try decode(Self.bt2020[..<slice] + message + Self.bt2020[slice...], key: true, pts: 1, by: decoder)
            decoder.flush()
            #expect(frames.all.map(\.width) == [320, 640])
            #expect(frames.all.last?.transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        }
    }

    @Test("parameter sets that name no colour are read as when a stream opens")
    func untaggedSets() {
        func color(tenBit: Bool, assumed: AVColorTransferCharacteristic?, height: Int32) -> AVColorTransferCharacteristic {
            var codecpar = avcodec_parameters_alloc()
            defer { avcodec_parameters_free(&codecpar) }
            codecpar!.pointee.width = height * 16 / 9; codecpar!.pointee.height = height
            HardwareVideoDecoder.resolveUntaggedColor(codecpar!, tenBit: tenBit, assumedHDR: assumed.map {
                ColorDescription(primaries: AVCOL_PRI_BT2020, transfer: $0, matrix: AVCOL_SPC_BT2020_NCL, range: AVCOL_RANGE_MPEG)
            })
            return codecpar!.pointee.color_trc
        }
        #expect(color(tenBit: true, assumed: AVCOL_TRC_SMPTE2084, height: 2160) == AVCOL_TRC_SMPTE2084)
        #expect(color(tenBit: true, assumed: nil, height: 2160) == AVCOL_TRC_UNSPECIFIED, "HDR that the picture before named is not this one's")
        #expect(color(tenBit: false, assumed: AVCOL_TRC_SMPTE2084, height: 1080) == AVCOL_TRC_UNSPECIFIED)
        #expect(color(tenBit: false, assumed: nil, height: 576) == AVCOL_TRC_SMPTE170M)
        #expect(AnnexBHEVCFeed.namesColor(extradata: Self.hdr))
    }

    #if DEBUG
    /// Without the report the session is never rebuilt, and every later key frame brings the new sets again.
    @Test("other parameter sets while the session is lost still ask for the rebuild", .enabled(if: hasHardware))
    func newSetsWhileLostAskForTheRebuild() throws {
        try opened { decoder, frames in
            decoder.onKeyframeWhileLost = { frames.call() }
            decoder.markSessionLostForTesting()
            let key = Array(Self.hdr.prefix(Self.hdrKeySize))
            try decode(key, key: true, pts: 0, by: decoder)
            try decode(key, key: true, pts: 1, by: decoder)
            #expect(frames.callCount == 2)
            #expect(decoder.rebuildSession())
            try decode(key, key: true, pts: 2, by: decoder)
            decoder.flush()
            #expect(frames.all.map(\.width) == [640])
        }
    }
    #endif

    @Test("a stream that never sends a key frame ends in an error", .enabled(if: hasHardware))
    func noKeyFrameIsReported() throws {
        try opened { decoder, frames in
            decoder.onDecodeStuck = { frames.call() }
            let picture = Array(Self.sdr.dropFirst(Self.sdrKeySize))
            for i in 0..<DecodeFailureRun.limitWithoutKeyFrames - 1 { try decode(picture, key: false, pts: Int64(i), by: decoder) }
            #expect(frames.callCount == 0)
            for i in 0..<10 { try decode(picture, key: false, pts: Int64(5000 + i), by: decoder) }
            #expect(frames.callCount == 1)
        }
    }

    @Test("a packet from before a flush does not use up the restart", .enabled(if: hasHardware))
    func stalePacketLeavesTheRestart() throws {
        try opened { decoder, frames in
            let key = Array(Self.sdr.prefix(Self.sdrKeySize)), picture = Array(Self.sdr.dropFirst(Self.sdrKeySize))
            let before = decoder.feedEpoch
            decoder.flush()
            try decode(key, key: true, pts: 0, by: decoder, epoch: before)
            try decode(picture, key: false, pts: 1, by: decoder, epoch: decoder.feedEpoch)
            decoder.flush()
            #expect(frames.all.isEmpty, "the picture after the flush still waits for a key frame")
        }
    }

    @Test("failures end the picture only when key frames did not heal it")
    func failureRun() {
        var run = DecodeFailureRun()
        func fail(_ count: Int) -> Int { (0..<count).filter { _ in run.noteFailure() }.count }
        run.noteKeyFrame()
        #expect(fail(DecodeFailureRun.limit + 100) == 0, "the next key frame may heal it")
        run.noteKeyFrame()
        #expect(fail(1) == 1)
        #expect(fail(5000) == 0, "told once")
        run = DecodeFailureRun()
        run.noteKeyFrame(); run.noteKeyFrame()
        #expect(fail(DecodeFailureRun.limit - 1) == 0)
        run.noteDecoded()
        #expect(fail(DecodeFailureRun.limit) == 0, "a picture in between starts the count again")
        run = DecodeFailureRun()
        for _ in 0..<3 { #expect(fail(DecodeFailureRun.limitWithoutKeyFrames - 1) == 0, "seeks that each wait for a key frame"); run.noteRestart() }
        run.noteKeyFrame(); run.noteKeyFrame()
        #expect(fail(DecodeFailureRun.limit - 1) == 0)
        run.noteRestart()
        #expect(fail(1) == 1, "a decoder that fails on key frames is not healed by a new session")
    }
}
