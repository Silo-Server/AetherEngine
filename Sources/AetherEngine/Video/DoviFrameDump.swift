// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreVideo
import AetherLibavcodec
import AetherLibavutil

/// One Profile 7 FEL frame composed with (FEL) and without (MEL) its residual, at full precision.
@_spi(Diagnostics)
public struct DoviFrameDump: Sendable {
    public let seconds: Double, width: Int, height: Int
    public let felLuma: Data, felChroma: Data, melLuma: Data, melChroma: Data
    public let l1AvgPQ: UInt16, l1MaxPQ: UInt16, residualDisabledByRpu: Bool
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static func doviFrameDump(url: URL, at seconds: Double, options: LoadOptions = .init()) throws -> DoviFrameDump {
        enum DumpError: Error { case noKeyframe, noRpu, noEnhancementLayer, decodeFailed, composeFailed, residualSwitchedOff }

        return try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders, profile: .stillExtraction) { video in
            guard let packet = video.seekKeyframe(at: seconds) else { throw DumpError.noKeyframe }
            defer { DoviStreamWalker.freePacket(packet) }
            let pts = Double(packet.pointee.pts) * av_q2d(video.timeBase)
            let layers = DoviRpuConverter.separateDualLayers(packet, extractEL: true)
            guard let el = layers.elPacket else { throw DumpError.noEnhancementLayer }
            defer { DoviStreamWalker.freePacket(el) }
            guard let raw = layers.rpuData, let parsed = DoviStreamWalker.parseRpuWithL1(raw) else { throw DumpError.noRpu }

            let blSlot = DoviStreamWalker.FrameSlot(), elSlot = DoviStreamWalker.FrameSlot()
            let bl = HardwareVideoDecoder(); defer { bl.close() }
            try bl.open(stream: video.stream) { b, _, _ in blSlot.set(b) }
            bl.decode(packet: packet); bl.flush()

            guard let elDecoder = try DoviStreamWalker.openEnhancementDecoder(from: el, timeBase: video.timeBase,
                                                                              onFrame: { b, _, _ in elSlot.set(b) }) else {
                throw DumpError.noEnhancementLayer
            }
            defer { elDecoder.close() }
            elDecoder.decode(packet: el); elDecoder.flush()

            guard let blBuffer = blSlot.value, let elBuffer = elSlot.value else { throw DumpError.decodeFailed }
            guard let composer = DoviFelComposer() else { throw DumpError.composeFailed }
            composer.chromaFormat = .yuv420
            guard DoviFelComposer.residualEnabled else { throw DumpError.residualSwitchedOff }

            func planes(_ buffer: CVPixelBuffer) -> (Data, Data) {
                CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                func plane(_ i: Int) -> Data {
                    let rowBytes = CVPixelBufferGetWidthOfPlane(buffer, i) * (i == 0 ? 2 : 4)
                    let rows = CVPixelBufferGetHeightOfPlane(buffer, i), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, i)
                    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, i)!
                    var out = Data(capacity: rowBytes * rows)
                    for y in 0..<rows { out.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: rowBytes) }
                    return out
                }
                return (plane(0), plane(1))
            }

            var felParams = parsed.params; felParams.ditherMode = .fullPrecision
            var melParams = parsed.params; melParams.ditherMode = .fullPrecision; melParams.flags.insert(.disableResidual)
            guard let fel = composer.compose(baseBuffer: blBuffer, enhancementBuffer: elBuffer, params: felParams),
                  let mel = composer.compose(baseBuffer: blBuffer, enhancementBuffer: elBuffer, params: melParams) else {
                throw DumpError.composeFailed
            }
            let felPlanes = planes(fel), melPlanes = planes(mel)
            return DoviFrameDump(seconds: pts, width: CVPixelBufferGetWidth(fel), height: CVPixelBufferGetHeight(fel),
                                 felLuma: felPlanes.0, felChroma: felPlanes.1, melLuma: melPlanes.0, melChroma: melPlanes.1,
                                 l1AvgPQ: parsed.avgPQ, l1MaxPQ: parsed.maxPQ,
                                 residualDisabledByRpu: parsed.params.flags.contains(.disableResidual))
        }
    }
}
#endif
