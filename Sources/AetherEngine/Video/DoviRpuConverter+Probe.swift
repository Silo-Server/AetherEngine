import Foundation
import AetherLibavcodec

/// Result of a `doviConvertProbe` run over a source's HEVC video stream.
public struct DoviConvertProbeResult: Sendable {
    public let packetsProcessed: Int, conversions: Int, failures: Int
    public let outputPath: String, videoStreamFound: Bool, enhancementLayerType: String?
}

extension AetherEngine {
    private nonisolated static let doviProbeStartCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    nonisolated static func doviProbeParameterSets(extradata: UnsafePointer<UInt8>?, size: Int, framing: VideoNALFraming) -> Data {
        guard let extradata, size > 0 else { return Data() }
        switch framing {
        case .annexB: return Data(bytes: extradata, count: size)
        case .lengthPrefixed:
            var out = Data()
            for nal in parseHVCCParameterSets(extradata, size) { out.append(contentsOf: doviProbeStartCode); out.append(contentsOf: nal) }
            return out
        }
    }

    nonisolated static func doviProbeAnnexB(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming) -> Data {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return Data() }
        var out = Data()
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
            out.append(contentsOf: doviProbeStartCode); out.append(nal, count: len)
        }
        return out
    }

    /// Walks every HEVC video packet, converts Profile 7 RPUs to Profile 8.1, and writes Annex B output for `dovi_tool`.
    public nonisolated static func doviConvertProbe(url: URL, outputPath: String,
                                                    options: LoadOptions = .init()) throws -> DoviConvertProbeResult {
        try DoviStreamWalker.withOptionalVideoStream(url: url, headers: options.httpHeaders) { video in
            guard let video else {
                return DoviConvertProbeResult(packetsProcessed: 0, conversions: 0, failures: 0,
                                              outputPath: outputPath, videoStreamFound: false, enhancementLayerType: nil)
            }
            let fd = open(outputPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }

            let ed = video.extradata, framing = video.hevcFraming
            try handle.write(contentsOf: doviProbeParameterSets(extradata: ed.ptr, size: ed.size, framing: framing))

            var packetsProcessed = 0, conversions = 0, failures = 0, elType: String?
            try video.forEachVideoPacket(swallowReadError: false) { packet in
                packetsProcessed += 1
                if elType == nil { elType = DoviRpuConverter.enhancementLayerType(packet, framing: framing) }
                if DoviRpuConverter.convertPacketToProfile81(packet, framing: framing) { conversions += 1 } else { failures += 1 }
                try handle.write(contentsOf: doviProbeAnnexB(packet, framing: framing))
                return true
            }
            return DoviConvertProbeResult(packetsProcessed: packetsProcessed, conversions: conversions, failures: failures,
                                          outputPath: outputPath, videoStreamFound: true, enhancementLayerType: elType)
        }
    }
}
