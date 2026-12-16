import Foundation
import CoreMedia
import CoreVideo
import IOSurface
import os
import Dovi
import AetherLibavformat

/// Extracts and rewraps AV1 Profile 10.1 Dolby Vision T.35 metadata OBUs into CoreVideo `DolbyVisionRPUData`.
enum AV1DolbyVisionRPU {
    nonisolated(unsafe) static var attachEnabled = true
    nonisolated(unsafe) static var softwareDecodeForced = false

    static func carriesProfile10_1(stream: UnsafeMutablePointer<AVStream>) -> Bool {
        guard let codecpar = stream.pointee.codecpar, codecpar.pointee.codec_id == AV_CODEC_ID_AV1,
              let dv = AetherEngine.dvConfig(stream: stream) else { return false }
        return dv.profile == 10 && dv.blCompatID == 1
    }

    static func attachmentPayload(temporalUnit data: UnsafePointer<UInt8>, size: Int) -> Data? {
        var i = 0
        while i < size {
            let h = data[i], obuType = (h >> 3) & 0x0F
            var start = i + 1 + Int((h >> 2) & 1), len = size - start
            if (h >> 1) & 1 == 1 {
                guard let (v, n) = leb128(data, size: size, at: start) else { return nil }
                len = v; start += n
            }
            guard start + len <= size else { return nil }
            if obuType == 5, let (mType, n) = leb128(data, size: size, at: start), mType == 4,
               let payload = rewrap(data + start + n, count: len - n) { return payload }
            i = start + len
        }
        return nil
    }

    private static func rewrap(_ t35: UnsafePointer<UInt8>, count: Int) -> Data? {
        guard count > 0, let rpu = DoviRpuGuard.parseAV1(t35, count) else { return nil }
        defer { dovi_rpu_free(rpu) }
        guard dovi_rpu_get_error(rpu) == nil, let nal = dovi_write_unspec62_nalu(rpu) else { return nil }
        defer { dovi_data_free(nal) }
        guard dovi_rpu_get_error(rpu) == nil, nal.pointee.len > 2,
              nal.pointee.data[0] == 0x7C, nal.pointee.data[1] == 0x01 else { return nil }
        return Data(bytes: nal.pointee.data + 2, count: Int(nal.pointee.len) - 2)
    }

    private static func leb128(_ data: UnsafePointer<UInt8>, size: Int, at offset: Int) -> (Int, Int)? {
        var value = 0
        for n in 0..<8 where offset + n < size {
            let byte = data[offset + n]; value |= Int(byte & 0x7F) << (7 * n)
            if byte & 0x80 == 0 { return (value, n + 1) }
        }
        return nil
    }
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static var attachesAV1DolbyVisionRPU: Bool {
        get { AV1DolbyVisionRPU.attachEnabled }
        set { AV1DolbyVisionRPU.attachEnabled = newValue }
    }
    @_spi(Diagnostics)
    public nonisolated static var decodesAV1DolbyVisionInSoftware: Bool {
        get { AV1DolbyVisionRPU.softwareDecodeForced }
        set { AV1DolbyVisionRPU.softwareDecodeForced = newValue }
    }
}

/// PTS-keyed bridge carrying AV1 Dolby Vision RPUs from `decode` to frame delivery.
final class AV1DolbyVisionRPUTable: @unchecked Sendable {
    private struct Key: Hashable, Sendable { let value: Int64, timescale: Int32; init(_ t: CMTime) { value = t.value; timescale = t.timescale } }
    private struct State: Sendable { var pending: [Key: Data] = [:], attached = 0, missing = 0 }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let logPrefix: String
    init(logPrefix: String) { self.logPrefix = logPrefix }

    func store(temporalUnit data: UnsafePointer<UInt8>, size: Int, pts: CMTime) {
        guard let rpu = AV1DolbyVisionRPU.attachmentPayload(temporalUnit: data, size: size) else { return }
        state.withLock { s in
            if s.pending.count > 256 { s.pending.removeAll(keepingCapacity: true) }
            s.pending[Key(pts)] = rpu
        }
    }

    func take(for pts: CMTime) -> Data? {
        let (rpu, msg) = state.withLock { s -> (Data?, String?) in
            let r = s.pending.removeValue(forKey: Key(pts))
            if r == nil { s.missing += 1 } else { s.attached += 1 }
            let log = (r != nil && s.attached == 1) || (r == nil && s.missing == 1) || (s.attached + s.missing) % 2400 == 0
            return (r, log ? "\(logPrefix) AV1 Dolby Vision RPU: \(s.attached) frame(s) attached, \(s.missing) without an RPU" + (r.map { " (latest \($0.count) bytes)" } ?? "") : nil)
        }
        if let msg { EngineLog.emitLazy(msg, category: .swPlayback) }
        return rpu
    }

    func discard(for pts: CMTime) { state.withLock { _ = $0.pending.removeValue(forKey: Key(pts)) } }
    func removeAll() { state.withLock { $0.pending.removeAll(keepingCapacity: true) } }

    static func attachingToOwnedOutput(_ rpu: Data?, normalized: CVPixelBuffer, original: CVPixelBuffer, copyOriginal: (CVPixelBuffer) -> CVPixelBuffer?) -> CVPixelBuffer {
        let output: CVPixelBuffer
        if normalized !== original { output = normalized }
        else if let copy = copyOriginal(original), copy !== original { output = copy }
        else { return original }
        attach(rpu, to: output); return output
    }

    static func attach(_ rpu: Data?, to buffer: CVImageBuffer) {
        let rpuKey = DoviDisplayMetadata.rpuDataKey as CFString
        let compatKey = DoviDisplayMetadata.compatibilityIDKey as CFString
        let compatID = DoviDisplayMetadata.profile81CompatibilityID as CFString
        let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        if let rpu {
            CVBufferSetAttachment(buffer, rpuKey, rpu as CFData, .shouldPropagate)
            CVBufferSetAttachment(buffer, compatKey, compatID, .shouldPropagate)
            if let surface { IOSurfaceSetValue(surface, rpuKey, rpu as CFData); IOSurfaceSetValue(surface, compatKey, compatID) }
        } else {
            CVBufferRemoveAttachment(buffer, rpuKey); CVBufferRemoveAttachment(buffer, compatKey)
            if let surface { IOSurfaceRemoveValue(surface, rpuKey); IOSurfaceRemoveValue(surface, compatKey) }
        }
    }
}

/// Copies a decoded frame into an owned pool buffer for AV1 Dolby Vision RPU attachment.
final class FrameCopier: @unchecked Sendable {
    private struct PoolState: @unchecked Sendable { var pool: CVPixelBufferPool?, key: (width: Int, height: Int, format: OSType)? }
    private let state = OSAllocatedUnfairLock(initialState: PoolState())

    func copy(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source), fmt = CVPixelBufferGetPixelFormatType(source)
        let pool: CVPixelBufferPool? = state.withLockUnchecked { s in
            if s.pool == nil || s.key.map({ $0 != (w, h, fmt) }) ?? true {
                let attrs: [String: Any] = [
                    kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                    kCVPixelBufferPixelFormatTypeKey as String: fmt,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true,
                ]
                var created: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 12] as CFDictionary, attrs as CFDictionary, &created)
                s.pool = created; s.key = (w, h, fmt)
            }
            return s.pool
        }
        guard let pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        for plane in 0..<CVPixelBufferGetPlaneCount(source) {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(source, plane), let to = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { return nil }
            let fromRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane), toRow = CVPixelBufferGetBytesPerRowOfPlane(dst, plane), n = min(fromRow, toRow)
            for row in 0..<CVPixelBufferGetHeightOfPlane(source, plane) { memcpy(to + row * toRow, from + row * fromRow, n) }
        }
        CVBufferRemoveAllAttachments(dst); CVBufferPropagateAttachments(source, dst)
        return dst
    }
}
