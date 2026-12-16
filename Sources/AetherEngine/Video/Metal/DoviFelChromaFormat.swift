#if DualLayerDolbyVision
import CoreVideo
import Foundation

/// Chroma sampling of a composed Dolby Vision frame (`AETHER_FEL_CHROMA`: `420` default, `422`/`444` experimental).
enum DoviFelChromaFormat: String, CaseIterable, Sendable {
    case yuv420 = "420"
    case yuv422 = "422"
    case yuv444 = "444"

    var pixelFormat: OSType {
        switch self {
        case .yuv420: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .yuv422: return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case .yuv444: return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        }
    }

    func chromaSize(width: Int, height: Int) -> (width: Int, height: Int) {
        switch self {
        case .yuv420: return ((width + 1) / 2, (height + 1) / 2)
        case .yuv422: return ((width + 1) / 2, height)
        case .yuv444: return (width, height)
        }
    }

    static func from(environmentValue: String?) -> DoviFelChromaFormat {
        environmentValue.flatMap { DoviFelChromaFormat(rawValue: $0.trimmingCharacters(in: .whitespaces)) } ?? .yuv420
    }

    static var fromEnvironment: DoviFelChromaFormat {
        from(environmentValue: ProcessInfo.processInfo.environment["AETHER_FEL_CHROMA"])
    }
}
#endif
