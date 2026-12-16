// Only with the DolbyVisionFelCurves trait (off by default).
#if DolbyVisionFelCurves
import AetherLibavcodec
import AetherLibavformat
import Foundation

@_spi(Diagnostics)
public struct FelCurveFoldResult: Sendable {
    /// Profile 8.1 RPU of every video frame in presentation order, without the 2-byte unspec62 NAL header.
    public let rpus: [[UInt8]]
    /// Presentation time of each entry in `rpus`, in the video stream's time base.
    public let pts: [Int64]
    public let scenesFitted: Int
    public let scenesWithoutResidual: Int
    public let scenesFailed: Int
    public let keyframeRefits: Int
    public let scenesRecovered: Int
    public let seconds: Double
}

extension AetherEngine {
    /// Diagnostic: runs a Profile 7 FEL source through the curve fold and returns the produced RPUs.
    @_spi(Diagnostics)
    public nonisolated static func felCurveFold(url: URL, options: LoadOptions = .init()) throws -> FelCurveFoldResult {
        let start = Date()
        return try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders) { video in
            guard video.stream.pointee.codecpar != nil else { throw AetherEngineError.noVideoStream }
            let framing = video.hevcFraming
            let lookahead = FelCurveLookahead(videoStreamIndex: Int32(video.videoIndex), stream: video.stream, framing: framing)
            var out: [(Int64, [UInt8])] = []
            while let packet = try lookahead.next(read: { try video.demuxer.readPacket() }) {
                defer { DoviStreamWalker.freePacket(packet) }
                guard packet.pointee.stream_index == Int32(video.videoIndex), let data = packet.pointee.data else { continue }
                let pts = DoviStreamWalker.packetPTS(packet)
                A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
                    guard (nal[0] >> 1) & 0x3F == 62, len > 2 else { return }
                    out.append((pts, [UInt8](UnsafeBufferPointer(start: nal + 2, count: len - 2))))
                }
            }
            out.sort { $0.0 < $1.0 }
            return FelCurveFoldResult(rpus: out.map(\.1), pts: out.map(\.0), scenesFitted: lookahead.scenesFitted,
                                      scenesWithoutResidual: lookahead.scenesWithoutResidual,
                                      scenesFailed: lookahead.scenesFailed, keyframeRefits: lookahead.keyframeRefits,
                                      scenesRecovered: lookahead.scenesRecovered, seconds: Date().timeIntervalSince(start))
        }
    }
}
#endif
