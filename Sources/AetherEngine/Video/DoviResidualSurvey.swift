// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreVideo
import AetherLibavcodec
import AetherLibavutil

/// Residual statistics (`inverseNlq(el_code)`) over one decoded enhancement-layer luma plane.
@_spi(Diagnostics)
public struct DoviResidualFrame: Sendable {
    public let seconds: Double, meanAbs: Double, meanSigned: Double, p99Abs: Int, visibleFraction: Double
    public let l1AvgPQ: UInt16, l1MaxPQ: UInt16
    public var averageLevelNits: Double { DoviResidualSurvey.nitsDelta(at: l1AvgPQ, codes: meanAbs) }
    public var highlightNits: Double { DoviResidualSurvey.nitsDelta(at: l1MaxPQ, codes: Double(p99Abs)) }
}

@_spi(Diagnostics)
public struct DoviResidualSurveyResult: Sendable {
    public let durationSeconds: Double, frames: [DoviResidualFrame], residualOffFrames: Int, failures: Int
}

enum DoviResidualSurvey {
    static func nitsDelta(at pq: UInt16, codes: Double) -> Double {
        let half = codes / 2
        let lo = UInt16(max(0, min(4095, Double(pq) - half))), hi = UInt16(max(0, min(4095, Double(pq) + half)))
        return DoviRpuSurvey.pqCodeToNits(hi) - DoviRpuSurvey.pqCodeToNits(lo)
    }

    static func inverseNlq(_ nlq: DoviNlqParams, elCode: Int) -> Int32 { DoviFelComposer.inverseNlq(nlq, elCode: elCode) }

    static func measure(luma buffer: CVPixelBuffer, nlq: DoviNlqParams) -> (meanAbs: Double, meanSigned: Double, p99Abs: Int, visible: Double)? {
        let lut = (0..<1024).map { inverseNlq(nlq, elCode: $0) }
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) >= 1, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0 else { return nil }

        var histogram = [Int](repeating: 0, count: 4096), sumAbs = 0, sumSigned = 0, visible = 0
        for y in 0..<height {
            let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width {
                let r = Int(lut[Int(row[x] >> 6)]), a = abs(r)
                sumAbs += a; sumSigned += r; if a >= 4 { visible += 1 }; histogram[min(a, 4095)] += 1
            }
        }
        let count = width * height
        var target = Int(Double(count) * 0.99), p99 = 0
        for (value, n) in histogram.enumerated() { target -= n; if target < 0 { p99 = value; break } }
        return (Double(sumAbs) / Double(count), Double(sumSigned) / Double(count), p99, Double(visible) / Double(count))
    }
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static func doviResidualSurvey(url: URL, points: Int = 48,
                                                      options: LoadOptions = .init()) throws -> DoviResidualSurveyResult {
        try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders, profile: .stillExtraction) { video in
            let duration = video.demuxer.duration, last = DoviStreamWalker.FrameSlot()
            var decoder: HardwareVideoDecoder?
            defer { decoder?.close() }
            var frames: [DoviResidualFrame] = [], residualOff = 0, failures = 0
            let totalPoints = max(1, points)

            for point in 0..<totalPoints {
                guard let packet = video.seekKeyframe(at: duration * (Double(point) + 0.5) / Double(totalPoints)) else {
                    failures += 1; continue
                }
                defer { DoviStreamWalker.freePacket(packet) }
                let seconds = Double(DoviStreamWalker.packetPTS(packet)) * av_q2d(video.timeBase)
                let layers = DoviRpuConverter.separateDualLayers(packet, extractEL: true)
                defer { DoviStreamWalker.freePacket(layers.elPacket) }
                guard let raw = layers.rpuData, let parsed = DoviStreamWalker.parseRpuWithL1(raw) else { failures += 1; continue }
                if parsed.params.flags.contains(.disableResidual) { residualOff += 1; continue }
                guard let el = layers.elPacket else { failures += 1; continue }
                if decoder == nil {
                    guard let d = try? DoviStreamWalker.openEnhancementDecoder(from: el, timeBase: video.timeBase,
                                                                               onFrame: { b, _, _ in last.set(b) }) else {
                        failures += 1; continue
                    }
                    decoder = d
                }
                _ = last.take(); decoder?.decode(packet: el); decoder?.flush()
                guard let picture = last.take(), let m = DoviResidualSurvey.measure(luma: picture, nlq: parsed.params.nlqY) else {
                    failures += 1; continue
                }
                frames.append(DoviResidualFrame(seconds: seconds, meanAbs: m.meanAbs, meanSigned: m.meanSigned, p99Abs: m.p99Abs,
                                                visibleFraction: m.visible, l1AvgPQ: parsed.avgPQ, l1MaxPQ: parsed.maxPQ))
            }
            return DoviResidualSurveyResult(durationSeconds: duration, frames: frames, residualOffFrames: residualOff, failures: failures)
        }
    }
}
#endif
