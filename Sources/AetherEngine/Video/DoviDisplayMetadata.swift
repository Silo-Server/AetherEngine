// Keys always compile (AV1 RPU route uses them too); composed-frame attach compiles with DualLayerDolbyVision.
import Foundation
import CoreVideo

/// Per-frame Dolby Vision display metadata attachments carried on a `CVPixelBuffer` and its backing `IOSurface`.
/// Sole home of the two undocumented platform key literals (`UndocumentedDolbyVisionKeysTests` enforces this).
enum DoviDisplayMetadata {
    static let rpuDataKey = "DolbyVisionRPUData"
    static let compatibilityIDKey = "DolbyCompatibilityID"

    /// Must stay a CFString `"1"`, never a CFNumber: tvOS `HDRProcessor` parses it with `CFStringGetIntValue`,
    /// which messages `-length` and crashes `backboardd` on a CFNumber (confirmed on Apple TV 4K, tvOS 27.0).
    static let profile81CompatibilityID = "1"
}

#if DualLayerDolbyVision
extension DoviDisplayMetadata {
    /// Attaches the Profile 8.1 RPU payload to `buffer`, or clears both attachments when nil/unusable.
    static func attach(rpuNAL nal: [UInt8]?, to buffer: CVPixelBuffer) {
        #if DEBUG
        let nal = DoviDisplayMetadataDebug.substitute(nal)
        #endif
        guard let payload = payload(fromNAL: nal) else {
            CVBufferRemoveAttachment(buffer, rpuDataKey as CFString)
            CVBufferRemoveAttachment(buffer, compatibilityIDKey as CFString)
            return
        }
        CVBufferSetAttachment(buffer, rpuDataKey as CFString, payload as CFData, .shouldPropagate)
        CVBufferSetAttachment(buffer, compatibilityIDKey as CFString, profile81CompatibilityID as CFString, .shouldPropagate)
    }

    /// Strips the `0x7C 0x01` unspec62 header while keeping emulation-prevention bytes (matching VideoToolbox output).
    static func payload(fromNAL nal: [UInt8]?) -> Data? {
        guard let nal, nal.count > 2 else { return nil }
        if nal[0] == 0x7C && nal[1] == 0x01 { return Data(nal.dropFirst(2)) }
        if nal[0] == 0x19 { return Data(nal) }
        return nil
    }
}
#endif
