import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Verifies a declared-interlaced H.264 stream against `AV_FRAME_FLAG_INTERLACED` on decoded frames (#232).
enum InterlaceProbe {
    enum Verdict: Equatable { case interlaced(afterFrames: Int), progressive(framesDecoded: Int), inconclusive(reason: String) }

    static let sampleFrameTarget = 40
    static let minimumFrames = 12
    static let packetBudget = 600
    static let wallClockBudget: TimeInterval = 3.0

    static func refutesDeclaredInterlace(_ verdict: Verdict) -> Bool {
        if case .progressive = verdict { return true }; return false
    }

    static func run(
        demuxer: Demuxer, streamIndex: Int32, sampleFrameTarget: Int = InterlaceProbe.sampleFrameTarget,
        minimumFrames: Int = InterlaceProbe.minimumFrames, packetBudget: Int = InterlaceProbe.packetBudget,
        wallClockBudget: TimeInterval = InterlaceProbe.wallClockBudget
    ) -> Verdict {
        guard streamIndex >= 0, let stream = demuxer.stream(at: streamIndex), let codecpar = stream.pointee.codecpar else {
            return .inconclusive(reason: "no video stream")
        }
        var framesDecoded = 0, interlacedAt: Int?
        do {
            _ = try FFmpegDecoderContext.sampleVideoFrames(
                demuxer: demuxer, streamIndex: streamIndex, codecpar: codecpar, skipLoopFilter: true,
                packetBudget: packetBudget, deadline: Date(timeIntervalSinceNow: wallClockBudget),
                shouldContinue: { interlacedAt == nil && framesDecoded < sampleFrameTarget }
            ) { frame in
                framesDecoded += 1
                if (frame.pointee.flags & (1 << 3)) != 0 { interlacedAt = framesDecoded; return false }
                return true
            }
        } catch FFmpegDecoderContext.Failure.allocation { return .inconclusive(reason: "no decoder") }
        catch FFmpegDecoderContext.Failure.parameters { return .inconclusive(reason: "parameters_to_context failed") }
        catch FFmpegDecoderContext.Failure.open(let code) { return .inconclusive(reason: "decoder open failed (\(code))") }
        catch { return .inconclusive(reason: "decoder open failed") }

        if let at = interlacedAt { return .interlaced(afterFrames: at) }
        return framesDecoded >= minimumFrames ? .progressive(framesDecoded: framesDecoded)
            : .inconclusive(reason: "only \(framesDecoded) frame(s) decoded")
    }
}
