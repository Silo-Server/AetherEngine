// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import os
import CoreVideo
import AetherLibavcodec

/// Diagnostic probe result for Dolby Vision Profile 7 FEL dual-layer Metal reconstruction.
@_spi(Diagnostics)
public struct FelProbeResult: Sendable {
    public let packetsProcessed: Int, framesReconstructed: Int, composedFrames: Int, width: Int, height: Int
    public let pixelFormat: String, isFEL: Bool, durationSeconds: Double, fps: Double
    public let avgLuma: Double, avgCb: Double, avgCr: Double, stdDevCb: Double, stdDevCr: Double, isChromaValid: Bool
    public let framesWithDVMetadata: Int, distinctDVPayloads: Int, firstDVPayloadBytes: Int, firstDVPayloadPrefix: String
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static func felDecodeProbe(url: URL, maxPackets: Int = 100,
                                                  options: LoadOptions = .init()) throws -> FelProbeResult {
        try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders) { video in
            video.demuxer.enableDolbyVisionEnhancementLayerJoin()
            VideoConfigRecord.completeHEVCRecordFromInBandParameterSets(demuxer: video.demuxer, streamIndex: video.videoIndex)
            guard let stream = video.demuxer.stream(at: video.videoIndex) else { throw AetherEngineError.noVideoStream }

            struct Stats: Sendable {
                var frames = 0, width = 0, height = 0, pixelFormat = ""
                var sumY = 0.0, sumCb = 0.0, sumCr = 0.0, sumSqCb = 0.0, sumSqCr = 0.0, samples = 0
                var framesWithDV = 0, payloads = Set<Data>(), firstBytes = 0, firstPrefix = ""
            }
            let stats = OSAllocatedUnfairLock(initialState: Stats())
            let startTime = CFAbsoluteTimeGetCurrent()
            let dualDecoder = DualLayerVideoDecoder(); defer { dualDecoder.close() }
            try dualDecoder.open(stream: stream) { pixelBuffer, _, _ in
                stats.withLockUnchecked { s in
                    if s.frames == 0 {
                        s.width = CVPixelBufferGetWidth(pixelBuffer); s.height = CVPixelBufferGetHeight(pixelBuffer)
                        s.pixelFormat = MetalFrameIO.fourCC(CVPixelBufferGetPixelFormatType(pixelBuffer))
                    }
                    if let rpu = CVBufferCopyAttachment(pixelBuffer, DoviDisplayMetadata.rpuDataKey as CFString, nil) as? Data {
                        s.framesWithDV += 1; s.payloads.insert(rpu)
                        if s.firstBytes == 0 {
                            s.firstBytes = rpu.count; s.firstPrefix = rpu.prefix(12).map { String(format: "%02x", $0) }.joined()
                        }
                    }
                    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
                    let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
                    if let yPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                       let uvPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
                        let y16 = yPtr.assumingMemoryBound(to: UInt16.self), uv16 = uvPtr.assumingMemoryBound(to: UInt16.self)
                        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) / 2
                        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) / 2
                        let stepX = max(1, (w / 2) / 32), stepY = max(1, (h / 2) / 16)
                        let cw = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1), ch = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                        for sy in stride(from: h / 4, to: h / 4 + h / 2, by: stepY) {
                            for sx in stride(from: w / 4, to: w / 4 + w / 2, by: stepX) {
                                let yv = Double(y16[sy * yStride + sx] >> 6), cx = sx * cw / w, cy = sy * ch / h
                                let cb = Double(uv16[cy * uvStride + cx * 2] >> 6), cr = Double(uv16[cy * uvStride + cx * 2 + 1] >> 6)
                                s.sumY += yv; s.sumCb += cb; s.sumCr += cr; s.sumSqCb += cb * cb; s.sumSqCr += cr * cr; s.samples += 1
                            }
                        }
                    }
                    s.frames += 1
                }
            }

            var packetsProcessed = 0
            if maxPackets > 0 {
                try video.forEachVideoPacket { packet in
                    packetsProcessed += 1; dualDecoder.decode(packet: packet); return packetsProcessed < maxPackets
                }
            }
            dualDecoder.flush()

            let s = stats.withLock { $0 }, elapsed = max(CFAbsoluteTimeGetCurrent() - startTime, 0.001)
            let n = Double(max(1, s.samples)), meanCb = s.sumCb / n, meanCr = s.sumCr / n
            let stdCb = sqrt(max(0, s.sumSqCb / n - meanCb * meanCb)), stdCr = sqrt(max(0, s.sumSqCr / n - meanCr * meanCr))
            let isChromaValid = !(abs(meanCb - 64.0) < 1.0 && stdCb < 1.0) && meanCb > 100.0
            return FelProbeResult(
                packetsProcessed: packetsProcessed, framesReconstructed: s.frames, composedFrames: dualDecoder.composedFrameCount,
                width: s.width, height: s.height, pixelFormat: s.pixelFormat, isFEL: dualDecoder.streamClassification == .fel,
                durationSeconds: elapsed, fps: Double(s.frames) / elapsed, avgLuma: s.sumY / n, avgCb: meanCb, avgCr: meanCr,
                stdDevCb: stdCb, stdDevCr: stdCr, isChromaValid: isChromaValid, framesWithDVMetadata: s.framesWithDV,
                distinctDVPayloads: s.payloads.count, firstDVPayloadBytes: s.firstBytes, firstDVPayloadPrefix: s.firstPrefix)
        }
    }

    @_spi(Diagnostics)
    public nonisolated static var felResidualEnabled: Bool {
        get { DoviFelComposer.residualEnabled }
        set { DoviFelComposer.residualEnabled = newValue }
    }
}
#endif
