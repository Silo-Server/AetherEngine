import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation

/// Clears `+genpts`-invented decode-order PTS on VFW-carried Matroska and AVI streams with reorder
/// delay (e.g. VC-1 in MKV, packed B-frame XviD in AVI) so decoder reorder owns PTS (#407).
/// Natively routable codecs (H.264/HEVC/AV1) keep PTS because the fMP4 muxer requires timestamps.
enum VFWDecodeOrderPTSRepair {
    struct StreamShape: Equatable, Sendable {
        var codecTag: UInt32
        var videoDelay: Int32
        var codecID: AVCodecID
    }

    static let nativelyRoutableCodecs: Set<AVCodecID> = [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1]

    static func suppressesGeneratedPTS(formatName: String, shape: StreamShape) -> Bool {
        guard containerWithholdsPTS(formatName), shape.videoDelay > 0 else { return false }
        if isMatroska(formatName), shape.codecTag == 0 { return false }
        return !nativelyRoutableCodecs.contains(shape.codecID)
    }

    static func containerWithholdsPTS(_ formatName: String) -> Bool {
        isMatroska(formatName) || isAVI(formatName)
    }

    static func isAVI(_ formatName: String) -> Bool {
        formatName.split(separator: ",").contains { $0 == "avi" }
    }

    static func isMatroska(_ formatName: String) -> Bool {
        formatName.split(separator: ",").contains { $0 == "matroska" || $0 == "webm" }
    }
}
