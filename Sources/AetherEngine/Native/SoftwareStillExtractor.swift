import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox
import AetherLibavcodec
import AetherLibavformat

/// Decodes one scrub still from retained DVR or VOD packets using a dedicated `SoftwareVideoDecoder` (#544, AE#605).
final class SoftwareStillExtractor: @unchecked Sendable {
    struct Limits {
        var maxPackets: Int = 900, maxSpanSeconds: Double = 12, reorderTail: Int = 4
        static let vod = Limits(maxPackets: 900, maxSpanSeconds: 12, reorderTail: 16)
    }

    private let decoder = SoftwareVideoDecoder(), videoStreamIndex: Int32, timeBaseSeconds: Double, limits: Limits
    private var isOpen = false

    init(stream: UnsafeMutablePointer<AVStream>, videoStreamIndex: Int32, timeBaseSeconds: Double,
         deinterlace: DeinterlaceConfig, limits: Limits = Limits()) throws {
        self.videoStreamIndex = videoStreamIndex; self.timeBaseSeconds = timeBaseSeconds; self.limits = limits
        decoder.deinterlaceConfig = deinterlace; decoder.decodesSingleThreaded = true
        try decoder.open(stream: stream) { _, _, _ in }
        isOpen = true
    }

    deinit { decoder.close() }
    func close() { guard isOpen else { return }; isOpen = false; decoder.close() }

    func still(from ring: PacketRingBuffer, targetPts: Double, maxWidth: Int, precise: Bool = true,
               isCancelled: @escaping () -> Bool = { false }, reportTime: ((Double, Bool) -> Void)? = nil,
               reportRange: ((Range<Double>) -> Void)? = nil) -> CGImage? {
        guard isOpen, timeBaseSeconds > 0, maxWidth > 0,
              let run = ring.stillRun(target: targetPts, maxPackets: limits.maxPackets, maxSpanSeconds: limits.maxSpanSeconds,
                                      reorderTail: limits.reorderTail, isCancelled: reportTime == nil ? nil : isCancelled),
              !run.isEmpty else { return nil }
        if reportTime != nil && !run.contains(where: { $0.pts >= targetPts }) { return nil }
        if let first = run.first, let end = run.dropFirst().first(where: { $0.isKeyframe })?.pts ?? run.map(\.pts).max(), end > first.pts {
            reportRange?(first.pts..<end)
        }
        return decodeRun(targetPts: targetPts, maxWidth: maxWidth, precise: precise, isCancelled: isCancelled, reportTime: reportTime) { shouldStop in
            for packet in run { if shouldStop() { break }; feed(packet) }
        }
    }

    func still(from run: [SoftwareStoredPacket], targetPts: Double, maxWidth: Int, precise: Bool = true,
               isCancelled: @escaping () -> Bool = { false }, reportTime: ((Double, Bool) -> Void)? = nil,
               reportRange: ((Range<Double>) -> Void)? = nil) -> CGImage? {
        guard isOpen, maxWidth > 0, let first = run.first, first.flags & AV_PKT_FLAG_KEY != 0 else { return nil }
        let video = run.filter { $0.streamIndex == videoStreamIndex && $0.pts != Int64.min && $0.timeBaseDenominator > 0 }
        func seconds(_ p: SoftwareStoredPacket) -> Double { Double(p.pts) * Double(p.timeBaseNumerator) / Double(p.timeBaseDenominator) }
        if let first = video.first {
            let start = seconds(first)
            let end = video.dropFirst().first(where: { $0.flags & AV_PKT_FLAG_KEY != 0 }).map(seconds) ?? video.map(seconds).max()
            if let end, end > start { reportRange?(start..<end) }
        }
        return decodeRun(targetPts: targetPts, maxWidth: maxWidth, precise: precise, isCancelled: isCancelled, reportTime: reportTime) { shouldStop in
            for stored in run {
                if shouldStop() { break }
                guard let p = try? stored.makeAVPacket() else { continue }
                var packet: UnsafeMutablePointer<AVPacket>? = p
                defer { trackedPacketFree(&packet) }
                p.pointee.stream_index = videoStreamIndex
                decoder.decode(packet: p, epoch: nil)
            }
        }
    }

    private func decodeRun(targetPts: Double, maxWidth: Int, precise: Bool, isCancelled: @escaping () -> Bool,
                           reportTime: ((Double, Bool) -> Void)?, feedRun: (() -> Bool) -> Void) -> CGImage? {
        let collector = FrameCollector(target: targetPts)
        decoder.onFrame = { pb, pts, _ in collector.append(pixelBuffer: pb, seconds: pts.seconds) }
        decoder.flush(resetFilterGraph: false)
        defer { decoder.onFrame = nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        feedRun { isCancelled() || (reportTime != nil && ContinuousClock.now >= deadline) || (!precise && collector.hasFrame) }
        let didRefine = precise && collector.coversTarget
        guard !isCancelled(), reportTime == nil || ContinuousClock.now < deadline,
              let best = (reportTime != nil && didRefine ? collector.refinedBest : collector.best) else { return nil }
        reportTime?(best.seconds, didRefine)
        return Self.image(from: best.pixelBuffer, maxWidth: maxWidth)
    }

    private func feed(_ packet: PacketRingBuffer.Packet) {
        guard !packet.bytes.isEmpty, let p = trackedPacketAlloc() else { return }
        var pkt: UnsafeMutablePointer<AVPacket>? = p
        defer { trackedPacketFree(&pkt) }
        guard av_new_packet(p, Int32(packet.bytes.count)) >= 0 else { return }
        packet.bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress, let dst = p.pointee.data { memcpy(dst, base, packet.bytes.count) }
        }
        p.pointee.pts = SourceTimestampBounds.roundedTicks(packet.pts / timeBaseSeconds) ?? Int64.min
        p.pointee.dts = p.pointee.pts
        p.pointee.flags = packet.isKeyframe ? AV_PKT_FLAG_KEY : 0
        p.pointee.stream_index = videoStreamIndex
        decoder.decode(packet: p, epoch: nil)
    }

    private final class FrameCollector: @unchecked Sendable {
        private struct State {
            var atOrBefore: (pixelBuffer: CVPixelBuffer, seconds: Double)?
            var earliest: (pixelBuffer: CVPixelBuffer, seconds: Double)?
            var atOrAfter: (pixelBuffer: CVPixelBuffer, seconds: Double)?
            var reachedTarget = false
        }
        private let state = OSAllocatedUnfairLock(uncheckedState: State()), target: Double
        init(target: Double) { self.target = target }

        func append(pixelBuffer: CVPixelBuffer, seconds: Double) {
            guard seconds.isFinite else { return }
            state.withLockUnchecked { s in
                if seconds >= target { s.reachedTarget = true }
                if seconds >= target, s.atOrAfter == nil || seconds < s.atOrAfter!.seconds { s.atOrAfter = (pixelBuffer, seconds) }
                if s.atOrBefore == nil && (s.earliest == nil || seconds < s.earliest!.seconds) { s.earliest = (pixelBuffer, seconds) }
                guard seconds <= target else { return }
                if s.atOrBefore == nil || seconds > s.atOrBefore!.seconds { s.atOrBefore = (pixelBuffer, seconds); s.earliest = nil }
            }
        }

        var hasFrame: Bool { state.withLockUnchecked { $0.earliest != nil || $0.atOrBefore != nil } }
        var coversTarget: Bool { state.withLockUnchecked { $0.atOrBefore != nil && $0.reachedTarget } }
        var best: (pixelBuffer: CVPixelBuffer, seconds: Double)? { state.withLockUnchecked { $0.atOrBefore ?? $0.earliest } }
        var refinedBest: (pixelBuffer: CVPixelBuffer, seconds: Double)? { state.withLockUnchecked { $0.atOrAfter } }
    }

    static func image(from pixelBuffer: CVPixelBuffer, maxWidth: Int) -> CGImage? {
        var cgImage: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage) == noErr,
              let source = cgImage, source.width > 0, source.height > 0 else { return nil }
        let (dstW, dstH) = FrameDecodeContext.displayDimensions(
            srcW: source.width, srcH: source.height, sar: sampleAspect(of: pixelBuffer), targetWidth: maxWidth)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: dstW, height: dstH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return source }
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage() ?? source
    }

    static func sampleAspect(of pixelBuffer: CVPixelBuffer) -> AVRational {
        guard let att = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferPixelAspectRatioKey, nil) as? [CFString: Any],
              let h = att[kCVImageBufferPixelAspectRatioHorizontalSpacingKey] as? Int,
              let v = att[kCVImageBufferPixelAspectRatioVerticalSpacingKey] as? Int, h > 0, v > 0 else {
            return AVRational(num: 1, den: 1)
        }
        return AVRational(num: Int32(h), den: Int32(v))
    }
}
