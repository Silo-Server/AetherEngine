import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1208: a bridged track kept its own sample counter across a gap in the source audio. After a
/// 2 s hole in a TrueHD track the E-AC-3 output ran 1.98 s ahead of the picture until the next seek,
/// because the counter only follows the source once per producer run. On VOD the bridge now fills
/// such a gap with silence of its own codec, like `fillAudioHole` does for stream-copied audio.
@Suite("Bridged audio across a source gap", .timeLimit(.minutes(3)))
struct Issue1208BridgeSourceGapTests {

    private static func makeWAV(sampleRate: Int, channels: Int, seconds: Double) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        var pcm = Data(capacity: frames * channels * 2)
        for n in 0..<frames {
            let v = Int16(9000 * sin(2 * .pi * 440 * Double(n) / Double(sampleRate)))
            for _ in 0..<channels {
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var d = Data()
        func str(_ s: String) { d.append(s.data(using: .ascii)!) }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(UInt32(36 + pcm.count)); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(UInt16(channels)); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        str("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    private final class Fixture {
        let demuxer = Demuxer()
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        var codecpar: UnsafeMutablePointer<AVCodecParameters>!
        var timeBase = AVRational(num: 1, den: 1)
        private(set) var skippedSeconds = 0.0

        /// Every packet from `gapAfter` seconds on moves `gapSeconds` later, as if the stretch between
        /// had been lost.
        convenience init(seconds: Double, gapAfter: Double, gapSeconds: Double) throws {
            try self.init(seconds: seconds) { $0 >= gapAfter ? gapSeconds : 0 }
        }

        /// Each packet moves by `shift(its original time)` seconds.
        init(seconds: Double, shift: (Double) -> Double) throws {
            try demuxer.open(reader: DataIOReader(data: makeWAV(sampleRate: 48_000, channels: 2, seconds: seconds)))
            let idx = demuxer.audioStreamIndex
            guard idx >= 0, let stream = demuxer.stream(at: idx) else { throw NSError(domain: "test", code: 1) }
            codecpar = stream.pointee.codecpar
            timeBase = stream.pointee.time_base
            while let packet = try demuxer.readPacket() {
                guard packet.pointee.stream_index == idx else {
                    var p: UnsafeMutablePointer<AVPacket>? = packet
                    trackedPacketFree(&p)
                    continue
                }
                let ticks = Int64((shift(Double(packet.pointee.pts) * av_q2d(timeBase)) / av_q2d(timeBase)).rounded())
                packet.pointee.pts += ticks
                packet.pointee.dts += ticks
                packets.append(packet)
            }
        }

        var lastSourceEnd: Double {
            guard let last = packets.last else { return 0 }
            return Double(last.pointee.pts + last.pointee.duration) * av_q2d(timeBase)
        }

        deinit {
            for p in packets {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
            demuxer.close()
        }

        /// Cuts the packets that start inside `skips` to one byte. The decoder rejects those, so they go in and
        /// give no audio while the times run on. With `closeUp` the times after them move back, so nothing jumps.
        func skip(_ skips: [Range<Double>], closeUp: Bool = false) {
            for packet in packets {
                let start = Double(packet.pointee.pts) * av_q2d(timeBase)
                if closeUp {
                    let ticks = Int64((skippedSeconds / av_q2d(timeBase)).rounded())
                    packet.pointee.pts -= ticks
                    packet.pointee.dts -= ticks
                }
                guard skips.contains(where: { $0.contains(start) }) else { continue }
                skippedSeconds += Double(packet.pointee.size) / Double(48_000 * 2 * 2)
                packet.pointee.size = 1
            }
        }
    }

    /// Feeds every packet plus the EOF flush and returns where the output ends, in seconds.
    private func outputEnd(_ fixture: Fixture, fillsGaps: Bool,
                           beforeFeed: (Int, AudioBridge) -> Void = { _, _ in }) throws -> (start: Double, end: Double, filled: [AudioBridge.FilledGap]) {
        let bridge = try AudioBridge(srcCodecpar: fixture.codecpar, srcTimeBase: fixture.timeBase, mode: .surroundCompat)
        defer { bridge.close() }
        bridge.setFillsSourceGaps(fillsGaps)
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var filled: [AudioBridge.FilledGap] = []
        for (i, p) in fixture.packets.enumerated() {
            beforeFeed(i, bridge)
            out.append(contentsOf: try bridge.feed(packet: p))
            filled.append(contentsOf: bridge.takeFilledGaps())
        }
        out.append(contentsOf: bridge.flush())
        let first = try #require(out.first), last = try #require(out.last)
        let end = Double(last.pointee.pts + last.pointee.duration) * av_q2d(bridge.encoderTimeBase)
        return (Double(first.pointee.pts) * av_q2d(bridge.encoderTimeBase), end, filled)
    }

    @Test("A gap in the source is filled, so the output still ends where the source does")
    func gapIsFilled() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: true)
        // Within one E-AC-3 frame (32 ms) plus the encoder's priming.
        #expect(abs(result.end - fixture.lastSourceEnd) < 0.05,
                "output ends at \(result.end)s, source at \(fixture.lastSourceEnd)s")
        #expect(result.filled.count == 1)
        let gap = try #require(result.filled.first)
        #expect(abs(gap.from - 1) < 0.03 && abs(gap.to - 2) < 0.03, "filled \(gap.from)-\(gap.to)s")
    }

    @Test("Without the fill (live, which corrects through noteTimelineJump) the counter runs on")
    func liveKeepsTheCounter() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: false)
        #expect(abs(result.end - (fixture.lastSourceEnd - 1)) < 0.05)
        #expect(result.filled.isEmpty)
    }

    @Test("A gap below the hole threshold is left alone")
    func jitterIsNoGap() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 0.1)
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty)
    }

    @Test("Timestamps that drift slowly against the samples are not a gap")
    func driftIsNoGap() throws {
        // 10 % slower timestamps: 0.3 s behind after 3 s, but no single step near a quarter second.
        let fixture = try Fixture(seconds: 3) { $0 * 0.1 }
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty)
    }

    @Test("A gap past the bridge's cap is left unfilled, and the next gap is still measured from there")
    func overCapThenGap() throws {
        let cap = AudioBridge.maxGapFillSeconds
        let fixture = try Fixture(seconds: 3) { t in
            (t >= 1 ? cap + 5 : 0) + (t >= 2 ? 1 : 0)
        }
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.count == 1)
        let gap = try #require(result.filled.first)
        #expect(abs((gap.to - gap.from) - 1) < 0.03, "filled \(gap.from)-\(gap.to)s")
    }

    /// A restart can decode a made-up time first, when the decoder rejects the timed head of a lace. That time places
    /// the sound, but the 0.3 s to the first real one is no gap. The 1 s between two real times later still is.
    @Test("A restart on a made-up time starts there and measures gaps from the first real time (AE#1366)")
    func madeUpRestartTimeIsNoGap() throws {
        let fixture = try Fixture(seconds: 3) { t in t == 0 ? 1 : (t < 2 ? 1.3 : 2.3) }
        SynthesizedAudioTime.mark(fixture.packets[0])
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(abs(result.start - 1) < 0.001, "starts at \(result.start)s")
        #expect(abs(result.end - 5) < 0.001, "3 s of sound and 1 s of silence from 1 s, but it ends at \(result.end)s")
        #expect(result.filled.count == 1, "filled \(result.filled)")
    }

    /// The decoder skips sixteen short stretches of a film and its packets run on: 1.06 s ahead by the end.
    @Test("Short stretches the decoder skips are filled, so the output still ends where the source does (AE#1268)")
    func decoderSkipsAreFilled() throws {
        let fixture = try Fixture(seconds: 3) { _ in 0 }
        fixture.skip([1.0..<1.06, 1.5..<1.56, 2.0..<2.06])
        #expect(fixture.skippedSeconds > 0.15)
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(abs(result.end - fixture.lastSourceEnd) < 0.001,
                "output ends at \(result.end)s, source at \(fixture.lastSourceEnd)s")
        #expect(result.filled.isEmpty, "no packet was lost, so the damaged-stretch check must not hear of it")
    }

    @Test("A packet without audio and without a jump after it is not filled, nor is any skip on live",
          arguments: [true, false])
    func skipsWithoutAJumpAreLeftAlone(closesUp: Bool) throws {
        let fixture = try Fixture(seconds: 3) { _ in 0 }
        let sourceEnd = fixture.lastSourceEnd
        fixture.skip([1.0..<1.06, 1.5..<1.56, 2.0..<2.06], closeUp: closesUp)
        let result = try outputEnd(fixture, fillsGaps: closesUp)
        #expect(abs(result.end - (sourceEnd - fixture.skippedSeconds)) < 0.001)
    }

    /// The last good packet before the skip is stamped 10 ms early. Measured from it alone, the skip looks 10 ms
    /// longer than the sound that is missing.
    @Test("A timestamp that is early before a skip adds no silence of its own", arguments: [true, false])
    func jitterBeforeASkipIsNotFilled(closesUp: Bool) throws {
        let fixture = try Fixture(seconds: 3) { _ in 0 }
        fixture.skip([1.0..<1.06], closeUp: closesUp)
        let skip = try #require(fixture.packets.firstIndex { $0.pointee.size == 1 })
        let early = Int64((0.01 / av_q2d(fixture.timeBase)).rounded())
        fixture.packets[skip - 1].pointee.pts -= early
        fixture.packets[skip - 1].pointee.dts -= early
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(abs(result.end - fixture.lastSourceEnd) < 0.001,
                "output ends at \(result.end)s, source at \(fixture.lastSourceEnd)s")
    }

    @Test("A noteTimelineJump offset (sequential seam) does not read as a gap")
    func timelineJumpIsNoGap() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let half = fixture.packets.count / 2
        let result = try outputEnd(fixture, fillsGaps: true) { i, bridge in
            if i == half { bridge.noteTimelineJump(deltaSeconds: 0.5) }
        }
        #expect(result.filled.count == 1)
        // The source's 1 s gap plus the 0.5 s jump, and nothing filled for the jump.
        #expect(abs(result.end - (fixture.lastSourceEnd + 0.5)) < 0.05)
    }
}
