import Foundation
import CoreVideo
import VideoToolbox
import os
import AetherLibavutil

/// Supplies codec-declared display metadata without mutating immutable VideoToolbox output.
/// Uses direct `CFEqual` checks and a cached SAR `CFDictionary` to eliminate per-frame bridging.
final class VideoToolboxOutputMetadataNormalizer: @unchecked Sendable {
    private struct PoolFormat: Equatable { let width: Int, height: Int, pixelFormat: OSType }
    private struct CachedSAR: @unchecked Sendable { var num: Int32 = 0, den: Int32 = 0, dict: CFDictionary? }
    private struct TransferState: @unchecked Sendable {
        var session: VTPixelTransferSession?, pool: CVPixelBufferPool?, format: PoolFormat?, loggedFailure = false
    }

    struct Outcomes: Equatable, Sendable {
        var asDecoded = 0, inPlace = 0, copied = 0, copyFailed = 0
        var total: Int { asDecoded + inPlace + copied + copyFailed }
    }

    private let transferState = OSAllocatedUnfairLock(initialState: TransferState())
    private let sarCache = OSAllocatedUnfairLock(initialState: CachedSAR())
    private let outcomes = OSAllocatedUnfairLock(initialState: Outcomes())

    func takeOutcomes() -> Outcomes { outcomes.withLock { defer { $0 = Outcomes() }; return $0 } }

    func applyingOutputMetadata(
        to imageBuffer: CVPixelBuffer, isModifiable: Bool, colorPrimaries: CFString?,
        transferFunction: CFString?, yCbCrMatrix: CFString?, pixelAspectRatio: AVRational?,
        hdr10: HDR10StaticMetadataSEI.Values = .none
    ) -> CVPixelBuffer {
        let sarDict = pixelAspectRatio.map { cachedSARDictionary(for: $0) }
        if Self.outputMetadataMatches(imageBuffer, colorPrimaries: colorPrimaries, transferFunction: transferFunction,
                                      yCbCrMatrix: yCbCrMatrix, pixelAspectRatio: pixelAspectRatio, sarDict: sarDict, hdr10: hdr10) {
            outcomes.withLock { $0.asDecoded += 1 }
            return imageBuffer
        }
        let destination: CVPixelBuffer
        if isModifiable {
            destination = imageBuffer
            outcomes.withLock { $0.inPlace += 1 }
        } else {
            guard let copiedBuffer = transferToOwnedBuffer(imageBuffer) else {
                outcomes.withLock { $0.copyFailed += 1 }
                if transferState.withLockUnchecked({ let f = !$0.loggedFailure; $0.loggedFailure = true; return f }) {
                    EngineLog.emitLazy("[HardwareVideoDecoder] unable to normalize immutable frame metadata", category: .swPlayback)
                }
                return imageBuffer
            }
            outcomes.withLock { $0.copied += 1 }
            destination = copiedBuffer
            CVBufferRemoveAllAttachments(destination)
            CVBufferPropagateAttachments(imageBuffer, destination)
        }
        Self.applyOutputMetadata(to: destination, colorPrimaries: colorPrimaries, transferFunction: transferFunction,
                                 yCbCrMatrix: yCbCrMatrix, sarDict: sarDict, hdr10: hdr10)
        return destination
    }

    private func cachedSARDictionary(for sar: AVRational) -> CFDictionary {
        sarCache.withLockUnchecked { s in
            if s.num == sar.num, s.den == sar.den, let dict = s.dict { return dict }
            let dict: CFDictionary = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(sar.num),
                                      kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(sar.den)] as NSDictionary
            s.num = sar.num; s.den = sar.den; s.dict = dict; return dict
        }
    }

    private static func applyOutputMetadata(
        to pb: CVPixelBuffer, colorPrimaries: CFString?, transferFunction: CFString?,
        yCbCrMatrix: CFString?, sarDict: CFDictionary?, hdr10: HDR10StaticMetadataSEI.Values
    ) {
        if let md = hdr10.masteringDisplay, propagatingAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey) == nil {
            CVBufferSetAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey, md as CFData, .shouldPropagate)
        }
        if let cll = hdr10.contentLightLevel, propagatingAttachment(pb, kCVImageBufferContentLightLevelInfoKey) == nil {
            CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey, cll as CFData, .shouldPropagate)
        }
        if let colorPrimaries { CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, colorPrimaries, .shouldPropagate) }
        if let transferFunction { CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, transferFunction, .shouldPropagate) }
        if let yCbCrMatrix { CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, yCbCrMatrix, .shouldPropagate) }
        if let sarDict { CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, sarDict, .shouldPropagate) }
        else { CVBufferRemoveAttachment(pb, kCVImageBufferPixelAspectRatioKey) }
    }

    @inline(__always)
    private static func propagatingAttachment(_ pb: CVPixelBuffer, _ key: CFString) -> CFTypeRef? {
        var mode = CVAttachmentMode.shouldPropagate
        guard let v = CVBufferCopyAttachment(pb, key, &mode), mode == .shouldPropagate else { return nil }
        return v
    }

    private static func outputMetadataMatches(
        _ pb: CVPixelBuffer, colorPrimaries: CFString?, transferFunction: CFString?, yCbCrMatrix: CFString?,
        pixelAspectRatio: AVRational?, sarDict: CFDictionary?, hdr10: HDR10StaticMetadataSEI.Values
    ) -> Bool {
        if let p = colorPrimaries { guard let v = propagatingAttachment(pb, kCVImageBufferColorPrimariesKey), CFEqual(v, p) else { return false } }
        if let t = transferFunction { guard let v = propagatingAttachment(pb, kCVImageBufferTransferFunctionKey), CFEqual(v, t) else { return false } }
        if let m = yCbCrMatrix { guard let v = propagatingAttachment(pb, kCVImageBufferYCbCrMatrixKey), CFEqual(v, m) else { return false } }
        if hdr10.masteringDisplay != nil, propagatingAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey) == nil { return false }
        if hdr10.contentLightLevel != nil, propagatingAttachment(pb, kCVImageBufferContentLightLevelInfoKey) == nil { return false }
        if let sar = pixelAspectRatio {
            guard let raw = propagatingAttachment(pb, kCVImageBufferPixelAspectRatioKey) else { return false }
            if let sarDict, CFEqual(raw, sarDict) { return true }
            guard let dict = raw as? NSDictionary else { return false }
            return (dict.object(forKey: kCVImageBufferPixelAspectRatioHorizontalSpacingKey) as? NSNumber)?.int64Value == Int64(sar.num)
                && (dict.object(forKey: kCVImageBufferPixelAspectRatioVerticalSpacingKey) as? NSNumber)?.int64Value == Int64(sar.den)
        }
        return !CVBufferHasAttachment(pb, kCVImageBufferPixelAspectRatioKey)
    }

    func reset() {
        let retired: VTPixelTransferSession? = transferState.withLockUnchecked { s in
            defer { s = TransferState() }; return s.session
        }
        if let retired { VTPixelTransferSessionInvalidate(retired) }
    }

    private func transferToOwnedBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        transferState.withLockUnchecked { s in
            if s.session == nil {
                var created: VTPixelTransferSession?
                guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr, let created else { return nil }
                VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
                s.session = created
            }
            let fmt = PoolFormat(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source), pixelFormat: CVPixelBufferGetPixelFormatType(source))
            if s.pool == nil || s.format != fmt {
                var created: CVPixelBufferPool?
                let attrs: NSDictionary = [
                    kCVPixelBufferPixelFormatTypeKey: fmt.pixelFormat, kCVPixelBufferWidthKey: fmt.width, kCVPixelBufferHeightKey: fmt.height,
                    kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(), kCVPixelBufferMetalCompatibilityKey: true,
                ]
                guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs, &created) == kCVReturnSuccess, let created else { return nil }
                s.pool = created; s.format = fmt
            }
            guard let session = s.session, let pool = s.pool else { return nil }
            var dst: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
            return (VTPixelTransferSessionTransferImage(session, from: source, to: dst) == noErr || copyPixels(from: source, to: dst)) ? dst : nil
        }
    }

    private func copyPixels(from source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        let planes = CVPixelBufferGetPlaneCount(source)
        guard planes == CVPixelBufferGetPlaneCount(destination) else { return false }
        if planes == 0 {
            guard let src = CVPixelBufferGetBaseAddress(source), let dst = CVPixelBufferGetBaseAddress(destination),
                  CVPixelBufferGetDataSize(source) == CVPixelBufferGetDataSize(destination) else { return false }
            memcpy(dst, src, CVPixelBufferGetDataSize(source)); return true
        }
        for plane in 0..<planes {
            guard let src = CVPixelBufferGetBaseAddressOfPlane(source, plane), let dst = CVPixelBufferGetBaseAddressOfPlane(destination, plane) else { return false }
            let rows = min(CVPixelBufferGetHeightOfPlane(source, plane), CVPixelBufferGetHeightOfPlane(destination, plane))
            let srcRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane), dstRow = CVPixelBufferGetBytesPerRowOfPlane(destination, plane), n = min(srcRow, dstRow)
            for row in 0..<rows { memcpy(dst.advanced(by: row * dstRow), src.advanced(by: row * srcRow), n) }
        }
        return true
    }

    deinit { reset() }
}
