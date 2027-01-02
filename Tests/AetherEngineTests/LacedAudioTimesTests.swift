import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1366: MakeMKV packs 16 TrueHD units of 0.833 ms into one Matroska block, and only the first keeps a time.
/// The producer makes up the others in whole milliseconds, 20 % too fast, and the bridge took the lead that built
/// up for lost audio. The units have to be TrueHD: FFmpeg works out the times of laced PCM itself.
@Suite("Audio laced into one Matroska block", .timeLimit(.minutes(3)), .offCooperativePool)
struct LacedAudioTimesTests {
    private static let unitSamples = 40, unitsPerBlock = 16, seconds = 5
    private static var blocks: Int { seconds * 48_000 / (unitSamples * unitsPerBlock) }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var _reason: HLSSegmentProducer.PumpExitReason?
        var reason: HLSSegmentProducer.PumpExitReason? { lock.withLock { _reason } }
        func finish(_ reason: HLSSegmentProducer.PumpExitReason) { lock.withLock { _reason = reason } }
    }

    @Test("Five seconds of it reach the encoder as five seconds, with no silence added (AE#1366)")
    func lacedUnitsGetNoSilence() async throws {
        let file = try Self.lacedMatroska()
        let untimed = try Self.untimedAudioPackets(file)
        #expect(untimed == Self.blocks * (Self.unitsPerBlock - 1),
                "the demuxer must leave all but the first unit of a block untimed, or this proves nothing: \(untimed)")

        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: file), formatHint: "matroska")
        defer { demuxer.close() }
        let videoIndex = demuxer.videoStreamIndex, audioIndex = demuxer.audioStreamIndex
        let video = try #require(demuxer.stream(at: videoIndex)), audio = try #require(demuxer.stream(at: audioIndex))
        let bridge = try AudioBridge(srcCodecpar: audio.pointee.codecpar, srcTimeBase: audio.pointee.time_base, mode: .lossless)
        defer { bridge.close() }
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 64)
        defer { cache.close() }
        cache.declareTarget(0)
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: videoIndex,
            video: .init(codecpar: UnsafePointer(video.pointee.codecpar), timeBase: video.pointee.time_base, codecTagOverride: nil),
            audio: .init(codecpar: UnsafePointer(try #require(bridge.encoderCodecpar)), timeBase: bridge.encoderTimeBase,
                         sourceStreamIndex: audioIndex, inputTimeBase: bridge.encoderTimeBase,
                         sourceTimeBase: audio.pointee.time_base, bridge: bridge),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 200,
            desiredFirstVideoTfdtPts: 0, segmentBoundaries: (0...Self.seconds).map { Int64($0) * 1000 },
            bufferAheadSegments: 64)
        let outcome = Outcome()
        producer.onPumpFinished = { outcome.finish($0) }
        producer.start()
        defer { producer.stop(); _ = producer.waitForFinish(timeout: 5) }
        try await waitFor { outcome.reason != nil }

        #expect(outcome.reason?.description == HLSSegmentProducer.PumpExitReason.eof.description)
        let stats = bridge.feedStats
        #expect(stats.packetsFed == Self.blocks * Self.unitsPerBlock)
        let added = Double(Int(stats.samplesEnqueued) - Self.seconds * 48_000) / 48
        #expect(added == 0, "\(added) ms of silence added to \(Self.seconds) s of unbroken sound")
    }

    // MARK: - The file

    private static func untimedAudioPackets(_ file: Data) throws -> Int {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: file), formatHint: "matroska")
        defer { demuxer.close() }
        var untimed = 0
        while let packet = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&p) }
            if packet.pointee.stream_index == demuxer.audioStreamIndex, packet.pointee.pts == Int64.min { untimed += 1 }
        }
        return untimed
    }

    private static func packets(of demuxer: Demuxer, stream: Int32) throws -> [(pts: Int64, key: Bool, bytes: [UInt8])] {
        var found: [(pts: Int64, key: Bool, bytes: [UInt8])] = []
        while let packet = try demuxer.readPacket() {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&p) }
            guard packet.pointee.stream_index == stream, let data = packet.pointee.data else { continue }
            found.append((packet.pointee.pts, packet.pointee.flags & AV_PKT_FLAG_KEY != 0,
                          Array(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))))
        }
        return found
    }

    /// The H.264 track of one committed fixture (a keyframe every second) beside the TrueHD units of another,
    /// which start on a major sync, repeated.
    private static func lacedMatroska() throws -> Data {
        let source = Demuxer()
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64, options: .ignoreUnknownCharacters))
        try source.open(reader: DataIOReader(data: data), formatHint: "matroska")
        defer { source.close() }
        let par = try #require(source.stream(at: source.videoStreamIndex)).pointee.codecpar.pointee
        let avcC = Array(UnsafeBufferPointer(start: try #require(par.extradata), count: Int(par.extradata_size)))

        // (ms, storage order, block), so that video goes ahead of audio of the same time.
        var clusters = [[(ms: Int, body: [UInt8])]](repeating: [], count: seconds)
        func add(track: UInt8, ms: Int, flags: UInt8, _ payload: [UInt8]) {
            guard ms / 1000 < seconds else { return }
            let rel = ms % 1000
            clusters[ms / 1000].append((rel, element([0xA3], [0x80 | track, UInt8(rel >> 8), UInt8(rel & 0xFF), flags] + payload)))
        }
        for frame in try packets(of: source, stream: source.videoStreamIndex) {
            add(track: 1, ms: Int(frame.pts), flags: frame.key ? 0x80 : 0, frame.bytes)
        }
        let sound = Demuxer()
        try sound.open(reader: DataIOReader(data: Issue1035TrueHDAtmosProbeTests.plain), formatHint: "matroska")
        defer { sound.close() }
        let units = try packets(of: sound, stream: sound.audioStreamIndex).map(\.bytes)
        try #require(!units.isEmpty)
        for block in 0..<blocks {
            let laced = (0..<unitsPerBlock).map { units[(block * unitsPerBlock + $0) % units.count] }
            // Keyframe, Xiph lacing: every size but the last.
            let sizes = laced.dropLast().flatMap { [UInt8](repeating: 255, count: $0.count / 255) + [UInt8($0.count % 255)] }
            add(track: 2, ms: block * unitSamples * unitsPerBlock / 48, flags: 0x82,
                [UInt8(unitsPerBlock - 1)] + sizes + laced.joined())
        }

        let videoTrack = element([0xD7], [1]) + element([0x73, 0xC5], [1]) + element([0x83], [1])
            + element([0x86], Array("V_MPEG4/ISO/AVC".utf8)) + element([0x63, 0xA2], avcC)
            + element([0xE0], element([0xB0], uint(Int(par.width))) + element([0xBA], uint(Int(par.height))))
        let audioTrack = element([0xD7], [2]) + element([0x73, 0xC5], [2]) + element([0x83], [2])
            + element([0x86], Array("A_TRUEHD".utf8)) + element([0x23, 0xE3, 0x83], uint(833_333))
            + element([0xE1], element([0xB5], float64(48_000)) + element([0x9F], [6]))
        let body = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], uint(1_000_000))
                           + element([0x44, 0x89], float64(Double(seconds * 1000))))
            + element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], videoTrack) + element([0xAE], audioTrack))
            + clusters.enumerated().flatMap { index, blocks in
                element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], uint(index * 1000))
                        + blocks.enumerated().sorted { ($0.element.ms, $0.offset) < ($1.element.ms, $1.offset) }.flatMap(\.element.body))
            }
        return Data(element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
                    + element([0x18, 0x53, 0x80, 0x67], body))
    }

    private static func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        id + [0x01] + (0..<7).reversed().map { UInt8(payload.count >> (8 * $0) & 0xFF) } + payload
    }
    private static func uint(_ value: Int) -> [UInt8] { (0..<4).reversed().map { UInt8(value >> (8 * $0) & 0xFF) } }
    private static func float64(_ value: Double) -> [UInt8] { (0..<8).reversed().map { UInt8(value.bitPattern >> (8 * UInt64($0)) & 0xFF) } }
}
