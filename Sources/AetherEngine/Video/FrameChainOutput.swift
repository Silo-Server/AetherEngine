import CoreVideo
import Foundation

/// Output colour volume declared by a frame chain stage (AE#957) so the display does not double tone-map.
enum FrameChainColorVolume: Equatable, Sendable {
    case unchanged
    case hdr10(HDR10StaticMetadata)
    static func ofChain(_ stages: [FrameChainColorVolume]) -> FrameChainColorVolume { stages.last { $0 != .unchanged } ?? .unchanged }
}

enum FrameChainOutputAttachments {
    static let inputGeometryKeys: Set<String> = [
        kCVImageBufferCleanApertureKey as String, kCVImageBufferPreferredCleanApertureKey as String,
        kCVImageBufferFieldCountKey as String, kCVImageBufferFieldDetailKey as String, kCVImageBufferDisplayDimensionsKey as String,
    ]

    static func carry(from input: CVPixelBuffer, to output: CVPixelBuffer, volume: FrameChainColorVolume) {
        CVBufferRemoveAllAttachments(output)
        if let attachments = CVBufferCopyAttachments(input, .shouldPropagate) as? [String: Any] {
            CVBufferSetAttachments(output, attachments.filter { !inputGeometryKeys.contains($0.key) } as CFDictionary, .shouldPropagate)
        }
        guard case .hdr10(let values) = volume else { return }
        CVBufferSetAttachment(output, kCVImageBufferMasteringDisplayColorVolumeKey, values.masteringDisplayColorVolume as CFData, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferContentLightLevelInfoKey, values.contentLightLevel as CFData, .shouldPropagate)
    }
}
