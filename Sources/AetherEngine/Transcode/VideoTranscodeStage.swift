import Foundation
import CoreMedia
import CoreVideo
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Segment-producer video transcode stage: decodes video, encodes via `VideoTranscoder` with
/// segment-aligned forced keyframes, and interleaves non-video packets in timestamp order.
final class VideoTranscodeStage: @unchecked Sendable {
    static let heldPacketSpanMicros: Int64 = 5_000_000
    static let heldPacketLimit = 2048

    private let transcoder: VideoTranscoder
    private let decoder = SoftwareVideoDecoder()
    private let videoStreamIndex: Int32, timeBase: AVRational
    private let timeBaseForStream: (Int32) -> AVRational?, isCancelled: () -> Bool
    private let desiredFirstTfdtPts: Int64, planAnchorPts: Int64, fallbackDurationTicks: Int64, restartTargetPts: Int64
    private let initialCutter: VODSegmentCutter

    private var cutter: VODSegmentCutter, run: UInt64, shiftTicks: Int64?
    private var lastFrameTicks = Int64.min, lastFrameDeltaTicks: Int64 = 0, encodeError: Error?
    private var encoded: [VideoTranscoder.EncodedFrame] = [], encodedHead = 0
    private var held: [UnsafeMutablePointer<AVPacket>] = [], heldHead = 0
    private var lastVideoOutMicros = Int64.min, sourceEnded = false, drained = false
    private var framesIn = 0, keyframesForced = 0
    private let startedAt = DispatchTime.now().uptimeNanoseconds

    init(transcoder: VideoTranscoder, stream: UnsafeMutablePointer<AVStream>, videoStreamIndex: Int32,
         timeBase: AVRational, cutter: VODSegmentCutter, desiredFirstTfdtPts: Int64, planAnchorPts: Int64,
         restartTargetPts: Int64, fallbackDurationTicks: Int64, timeBaseForStream: @escaping (Int32) -> AVRational?,
         isCancelled: @escaping () -> Bool) throws {
        self.transcoder = transcoder; self.videoStreamIndex = videoStreamIndex; self.timeBase = timeBase
        self.initialCutter = cutter; self.cutter = cutter
        self.desiredFirstTfdtPts = desiredFirstTfdtPts; self.planAnchorPts = planAnchorPts
        self.restartTargetPts = restartTargetPts; self.fallbackDurationTicks = max(1, fallbackDurationTicks)
        self.timeBaseForStream = timeBaseForStream; self.isCancelled = isCancelled
        self.run = transcoder.beginRun()
        decoder.deinterlaceConfig = DeinterlaceConfig(
            mode: transcoder.deinterlace.mode, fieldRate: transcoder.deinterlace.fieldRate,
            decomb: transcoder.deinterlace.decomb, sourceFrameRate: .init(stream: stream))
        try decoder.open(stream: stream) { [unowned self] pixelBuffer, pts, _ in self.receive(pixelBuffer, pts: pts) }
        armSkip()
    }

    deinit { close() }

    func next(_ read: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            encoded.append(contentsOf: try transcoder.takeOutput(run: run))
            if let packet = popReady() { return packet }
            if let encodeError { throw encodeError }
            if sourceEnded {
                if !drained {
                    drained = true; decoder.drainForEndOfStream(); transcoder.completeFrames(); logTotals(); continue
                }
                return nil
            }
            guard let packet = try read() else { sourceEnded = true; continue }
            if packet.pointee.stream_index == videoStreamIndex {
                framesIn += 1; decoder.decode(packet: packet, epoch: nil)
                var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned)
            } else {
                held.append(packet)
            }
        }
    }

    func reset() {
        decoder.flush(); run = transcoder.beginRun()
        encoded.removeAll(keepingCapacity: true); encodedHead = 0; freeHeld()
        cutter = initialCutter; shiftTicks = nil
        lastFrameTicks = Int64.min; lastFrameDeltaTicks = 0; lastVideoOutMicros = Int64.min
        sourceEnded = false; drained = false; armSkip()
    }

    func close() { decoder.close(); freeHeld(); encoded.removeAll(); encodedHead = 0 }

    private func armSkip() {
        decoder.skipUntilPTS = restartTargetPts == Int64.min ? nil : SourceTimestampBounds.cmTime(ticks: restartTargetPts, timeBase: timeBase)
    }

    private func receive(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard encodeError == nil, let ticks = sourceTicks(pts) else { return }
        let frameTicks = lastFrameTicks != Int64.min && ticks <= lastFrameTicks ? lastFrameTicks &+ 1 : ticks
        if lastFrameTicks != Int64.min { lastFrameDeltaTicks = frameTicks &- lastFrameTicks }
        lastFrameTicks = frameTicks

        let opensSegment: Bool
        if let shiftTicks {
            let itemTicks = frameTicks &- shiftTicks
            opensSegment = cutter.peekIndex(pts: itemTicks, isKeyframe: true) != cutter.current
            if opensSegment { _ = cutter.index(pts: itemTicks, isKeyframe: true) }
        } else {
            let pinned = HLSSegmentProducer.pinnedFirstTfdtPts(actualFirstDts: frameTicks, desiredTfdtPts: desiredFirstTfdtPts, planAnchorPts: planAnchorPts)
            shiftTicks = SourceTimestampBounds.difference(frameTicks, pinned)
            _ = cutter.index(pts: pinned, isKeyframe: true)
            opensSegment = true
        }
        if opensSegment { keyframesForced += 1 }
        do {
            try transcoder.encode(pixelBuffer, ptsTicks: frameTicks,
                                  durationTicks: lastFrameDeltaTicks > 0 ? lastFrameDeltaTicks : fallbackDurationTicks,
                                  timeBase: timeBase, forceKeyframe: opensSegment, run: run, isCancelled: isCancelled)
        } catch { encodeError = error }
    }

    private func sourceTicks(_ time: CMTime) -> Int64? {
        guard time.isValid, timeBase.num > 0, timeBase.den > 0 else { return nil }
        let scaled = CMTimeConvertScale(time, timescale: timeBase.den, method: .roundHalfAwayFromZero)
        return scaled.isValid ? scaled.value / Int64(timeBase.num) : nil
    }

    private func popReady() -> UnsafeMutablePointer<AVPacket>? {
        let nextHeld = heldHead < held.count ? held[heldHead] : nil
        if encodedHead < encoded.count {
            let frame = encoded[encodedHead]
            let videoMicros = micros(frame.ptsTicks, timeBase)
            if let nextHeld, !(micros(of: nextHeld).map({ $0 >= videoMicros }) ?? false) { return popHeld() }
            encodedHead += 1
            if encodedHead == encoded.count { encoded.removeAll(keepingCapacity: true); encodedHead = 0 }
            lastVideoOutMicros = videoMicros
            guard let packet = frame.takePacket(streamIndex: videoStreamIndex) else {
                encodeError = VideoTranscoderError.encodeFailed(status: -1); return nil
            }
            return packet
        }
        guard let nextHeld else { return nil }
        guard let heldMicros = micros(of: nextHeld) else { return popHeld() }
        if drained || heldMicros <= lastVideoOutMicros || (held.count - heldHead) > Self.heldPacketLimit { return popHeld() }
        if let newest = held.last, let newestMicros = micros(of: newest),
           newestMicros &- heldMicros > Self.heldPacketSpanMicros, !transcoder.hasFramesInFlight { return popHeld() }
        return nil
    }

    private func popHeld() -> UnsafeMutablePointer<AVPacket>? {
        guard heldHead < held.count else { return nil }
        let packet = held[heldHead]; heldHead += 1
        if heldHead == held.count { held.removeAll(keepingCapacity: true); heldHead = 0 }
        return packet
    }

    private func freeHeld() {
        for i in heldHead..<held.count { var p: UnsafeMutablePointer<AVPacket>? = held[i]; av_packet_free(&p) }
        held.removeAll(keepingCapacity: true); heldHead = 0
    }

    private func micros(_ ticks: Int64, _ tb: AVRational) -> Int64 { av_rescale_q(ticks, tb, AVRational(num: 1, den: AV_TIME_BASE)) }

    private func micros(of packet: UnsafeMutablePointer<AVPacket>) -> Int64? {
        let stamp = packet.pointee.dts != Int64.min ? packet.pointee.dts : packet.pointee.pts
        guard stamp != Int64.min, let tb = timeBaseForStream(packet.pointee.stream_index), tb.num > 0, tb.den > 0 else { return nil }
        return micros(stamp, tb)
    }

    private func logTotals() {
        let seconds = Double(DispatchTime.now().uptimeNanoseconds &- startedAt) / 1e9, totals = transcoder.totals
        EngineLog.emitLazy("[Transcode] producer run ended: \(framesIn) packets in, \(keyframesForced) keyframes placed, encoder totals \(totals.frames) frames / \(totals.bytes / 1024) KiB, \(String(format: "%.1f", seconds)) s on this producer", category: .session)
    }
}
