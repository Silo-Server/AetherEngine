import Foundation
import AetherLibavcodec
import AetherLibavutil
import Dovi

/// In-place DV P7 -> P8.1 rewrite (drops unspec63 EL, rewrites unspec62 RPU via libdovi mode 2)
/// and dual-layer packet separation.
public enum DoviRpuConverter {
    private static let nalTypeRPU: UInt8 = 62
    private static let nalTypeEL: UInt8 = 63
    private static let lengthPrefixSize = 4

    private static func canRebuild(_ framing: VideoNALFraming) -> Bool {
        framing == .annexB || framing == .lengthPrefixed(size: lengthPrefixSize)
    }

    struct DualLayerPacketResult: @unchecked Sendable {
        let elPacket: UnsafeMutablePointer<AVPacket>?
        let rpuData: [UInt8]?
        let convertedRpu: [UInt8]?
        #if DualLayerDolbyVision
        let rpuParams: DoviMetalParams?
        private let storedBaseLayerRpu: [UInt8]?
        fileprivate var lazyBaseLayer = false
        /// Mapping-preserving Profile 8.1 RPU for raw base-layer bypass frames; computed lazily on demand.
        var baseLayerRpu: [UInt8]? {
            if let storedBaseLayerRpu { return storedBaseLayerRpu }
            guard lazyBaseLayer, let rpuData else { return nil }
            return DoviRpuConverter.baseLayerRpu(fromRawRPU: rpuData, isFEL: isFEL)
        }
        #endif
        let isFEL: Bool
        let isMEL: Bool
        let success: Bool
        let usesPreviousMapping: Bool
        let disableResidual: Bool

        #if DualLayerDolbyVision
        init(elPacket: UnsafeMutablePointer<AVPacket>?, rpuData: [UInt8]?, convertedRpu: [UInt8]? = nil,
             baseLayerRpu: [UInt8]? = nil, rpuParams: DoviMetalParams? = nil, isFEL: Bool, isMEL: Bool = false,
             success: Bool, usesPreviousMapping: Bool = false, disableResidual: Bool = false) {
            self.elPacket = elPacket; self.rpuData = rpuData; self.convertedRpu = convertedRpu
            self.storedBaseLayerRpu = baseLayerRpu; self.rpuParams = rpuParams
            self.isFEL = isFEL; self.isMEL = isMEL; self.success = success
            self.usesPreviousMapping = usesPreviousMapping; self.disableResidual = disableResidual
        }
        #else
        init(elPacket: UnsafeMutablePointer<AVPacket>?, rpuData: [UInt8]?, convertedRpu: [UInt8]? = nil,
             isFEL: Bool, isMEL: Bool = false, success: Bool, usesPreviousMapping: Bool = false,
             disableResidual: Bool = false) {
            self.elPacket = elPacket; self.rpuData = rpuData; self.convertedRpu = convertedRpu
            self.isFEL = isFEL; self.isMEL = isMEL; self.success = success
            self.usesPreviousMapping = usesPreviousMapping; self.disableResidual = disableResidual
        }
        #endif
    }

    enum StreamKind: Sendable, Equatable { case undetermined, fel, mel }

    static func classifyStream(_ result: DualLayerPacketResult) -> StreamKind {
        result.isMEL ? .mel : (result.isFEL ? .fel : .undetermined)
    }

    private struct Piece { let base: UnsafePointer<UInt8>; let count: Int; let isInPacket: Bool }

    private static func framedSize(_ pieces: [Piece]) -> Int {
        pieces.reduce(0) { $0 + lengthPrefixSize + $1.count }
    }

    private static func writePieces(
        _ pieces: [Piece], into dst: UnsafeMutablePointer<UInt8>, emitsStartCodes: Bool, skipSameAddress: Bool
    ) {
        var w = 0
        for p in pieces {
            if emitsStartCodes { dst[w] = 0; dst[w + 1] = 0; dst[w + 2] = 0; dst[w + 3] = 1 }
            else { PacketNALPass.writeLength(p.count, width: lengthPrefixSize, into: dst + w) }
            let payloadDst = dst + w + lengthPrefixSize
            if p.count > 0 && !(skipSameAddress && UnsafePointer(payloadDst) == p.base) {
                memmove(payloadDst, p.base, p.count)
            }
            w += lengthPrefixSize + p.count
        }
    }

    private static func buildPacketBuffer(_ pieces: [Piece], total: Int, emitsStartCodes: Bool) -> UnsafeMutablePointer<AVBufferRef>? {
        guard let (ref, dst) = PacketNALPass.allocPaddedBuffer(total: total) else { return nil }
        writePieces(pieces, into: dst, emitsStartCodes: emitsStartCodes, skipSameAddress: false)
        return ref
    }

    /// Safe in-place compaction when `packet.buf` is writable, fits `total + padding`, and no piece overlaps
    /// an unread in-packet piece. Runs strictly AFTER `elPieces` copy.
    private static func compactInPlace(
        _ packet: UnsafeMutablePointer<AVPacket>, pieces: [Piece], total: Int, emitsStartCodes: Bool
    ) -> Bool {
        guard let buf = packet.pointee.buf, av_buffer_is_writable(buf) != 0,
              let bufData = buf.pointee.data else { return false }
        let bufSize = Int(buf.pointee.size), pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard total <= Int(Int32.max), total + pad <= bufSize else { return false }

        func canWrite(at dst: UnsafeMutablePointer<UInt8>) -> Bool {
            var w = 0
            for i in pieces.indices {
                let p = pieces[i], destPayload = UnsafePointer(dst + w + lengthPrefixSize)
                if p.isInPacket {
                    guard destPayload <= p.base else { return false }
                } else if let next = pieces[(i + 1)...].first(where: \.isInPacket) {
                    guard destPayload + p.count <= next.base else { return false }
                }
                w += lengthPrefixSize + p.count
            }
            return true
        }

        let dst: UnsafeMutablePointer<UInt8>
        if let pktData = packet.pointee.data, pktData >= bufData,
           pktData - bufData <= bufSize, total + pad <= bufSize - (pktData - bufData), canWrite(at: pktData) {
            dst = pktData
        } else if canWrite(at: bufData) {
            dst = bufData
        } else { return false }

        writePieces(pieces, into: dst, emitsStartCodes: emitsStartCodes, skipSameAddress: true)
        memset(dst + total, 0, pad)
        packet.pointee.data = dst
        packet.pointee.size = Int32(total)
        return true
    }

    static func convertedUnspec62(
        _ rpu: OpaquePointer, removeMapping: Bool = false, keepMapping: Bool = false,
        rewrite: ((OpaquePointer) -> Bool)? = nil
    ) -> UnsafePointer<DoviData>? {
        if keepMapping { _ = dovi_convert_rpu_with_mode(rpu, 1) }
        guard dovi_convert_rpu_with_mode(rpu, 2) == 0 else { return nil }
        if let rewrite { _ = rewrite(rpu) }
        #if DualLayerDolbyVision
        if removeMapping, dovi_rpu_remove_mapping(rpu) != 0 { return nil }
        #endif
        return dovi_write_unspec62_nalu(rpu)
    }

    #if DualLayerDolbyVision
    static func mappingPreservedUnspec62(_ nal: UnsafePointer<UInt8>, _ len: Int, isFEL: Bool) -> UnsafePointer<DoviData>? {
        guard let rpu = DoviRpuGuard.parse(nal, len) else { return nil }
        defer { dovi_rpu_free(rpu) }
        if isFEL, dovi_convert_rpu_with_mode(rpu, 1) != 0 { return nil }
        guard dovi_convert_rpu_with_mode(rpu, 2) == 0 else { return nil }
        return dovi_write_unspec62_nalu(rpu)
    }

    /// Computes the mapping-preserving Profile 8.1 unspec62 NAL on demand for raw base-layer bypass frames.
    static func baseLayerRpu(fromRawRPU raw: [UInt8], isFEL: Bool) -> [UInt8]? {
        raw.withUnsafeBufferPointer { buf -> [UInt8]? in
            guard let base = buf.baseAddress,
                  let data = mappingPreservedUnspec62(base, buf.count, isFEL: isFEL) else { return nil }
            defer { dovi_data_free(data) }
            guard let ptr = data.pointee.data, data.pointee.len > 0 else { return nil }
            return [UInt8](UnsafeBufferPointer(start: ptr, count: data.pointee.len))
        }
    }
    #endif

    static func separateDualLayers(
        _ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming = .lengthPrefixed(size: 4),
        extractEL: Bool = true, useCustomBlockSource: Bool = false, extractParams: Bool = true,
        keepMapping: Bool = false, rpuRewrite: ((OpaquePointer) -> Bool)? = nil
    ) -> DualLayerPacketResult {
        let untouched = DualLayerPacketResult(elPacket: nil, rpuData: nil, isFEL: false, success: true)
        guard let data = packet.pointee.data, packet.pointee.size > 4, canRebuild(framing) else { return untouched }
        let rawPtr = UnsafePointer(data), keepRpuBytes = extractEL || extractParams

        var pieces: [Piece] = [], elPieces: [Piece] = [], rewritten: [UnsafePointer<DoviData>] = []
        pieces.reserveCapacity(16)
        defer { for b in rewritten { dovi_data_free(b) } }
        var rawRpu: [UInt8]?, convertedRpu: [UInt8]?
        #if DualLayerDolbyVision
        var rpuParams: DoviMetalParams?
        #endif
        var converted = false, isFEL = false, isMEL = false, hadEL = false, degraded = false
        var usesPrevious = false, disableResidual = false

        PacketNALPass.forEach(UnsafeBufferPointer(start: rawPtr, count: Int(packet.pointee.size)), framing: framing) { unit in
            let nal = rawPtr + unit.payloadRange.lowerBound, len = unit.payloadRange.count
            switch (nal[0] >> 1) & 0x3F {
            case nalTypeRPU:
                let thisRaw: [UInt8]? = keepRpuBytes ? [UInt8](UnsafeBufferPointer(start: nal, count: len)) : nil
                guard let rpu = DoviRpuGuard.parse(nal, len) else { degraded = true; return true }
                defer { dovi_rpu_free(rpu) }
                #if DualLayerDolbyVision
                let thisParams: DoviMetalParams? = extractParams ? DoviFelComposer.parseRpuParameters(rpu: rpu) : nil
                let composedForm = keepRpuBytes
                #else
                let composedForm = false
                #endif
                var thisPrev = false, thisDisable = false, thisFEL = false, thisMEL = false
                if keepRpuBytes, let hdr = dovi_rpu_get_header(rpu) {
                    thisPrev = hdr.pointee.use_prev_vdr_rpu_flag
                    thisDisable = hdr.pointee.disable_residual_flag
                    if let el = hdr.pointee.el_type {
                        switch String(cString: el) { case "FEL": thisFEL = true; case "MEL": thisMEL = true; default: break }
                    }
                    dovi_rpu_free_header(hdr)
                }
                guard let out = convertedUnspec62(rpu, removeMapping: composedForm, keepMapping: keepMapping, rewrite: rpuRewrite) else {
                    degraded = true; return true
                }
                guard let outData = out.pointee.data, out.pointee.len > 0 else { dovi_data_free(out); degraded = true; return true }
                rewritten.append(out)
                if !useCustomBlockSource { pieces.append(Piece(base: outData, count: out.pointee.len, isInPacket: false)) }
                converted = true; rawRpu = thisRaw
                convertedRpu = keepRpuBytes ? [UInt8](UnsafeBufferPointer(start: outData, count: out.pointee.len)) : nil
                #if DualLayerDolbyVision
                rpuParams = thisParams
                #endif
                usesPrevious = thisPrev; disableResidual = thisDisable; isFEL = thisFEL; isMEL = thisMEL
            case nalTypeEL:
                hadEL = true
                if extractEL && len > 2 { elPieces.append(Piece(base: nal + 2, count: len - 2, isInPacket: true)) }
            default:
                if !useCustomBlockSource { pieces.append(Piece(base: nal, count: len, isInPacket: true)) }
            }
            return true
        }

        var allocFailed = false
        let emitsSC = framing == .annexB
        var elPacket: UnsafeMutablePointer<AVPacket>?
        let elTotal = framedSize(elPieces)
        if extractEL, elTotal > 0 {
            var opt = trackedPacketAlloc()
            if let elPkt = opt, let elRef = buildPacketBuffer(elPieces, total: elTotal, emitsStartCodes: emitsSC) {
                elPkt.pointee.pts = packet.pointee.pts; elPkt.pointee.dts = packet.pointee.dts
                elPkt.pointee.duration = packet.pointee.duration; elPkt.pointee.flags = packet.pointee.flags
                elPkt.pointee.stream_index = packet.pointee.stream_index
                elPkt.pointee.buf = elRef; elPkt.pointee.data = elRef.pointee.data; elPkt.pointee.size = Int32(elTotal)
                elPacket = elPkt
            } else {
                if opt != nil { trackedPacketFree(&opt) }
                allocFailed = true
            }
        }

        if (converted || hadEL || degraded), !useCustomBlockSource {
            let total = framedSize(pieces)
            if total > 0 && !compactInPlace(packet, pieces: pieces, total: total, emitsStartCodes: emitsSC) {
                if let ref = buildPacketBuffer(pieces, total: total, emitsStartCodes: emitsSC) {
                    av_buffer_unref(&packet.pointee.buf)
                    packet.pointee.buf = ref; packet.pointee.data = ref.pointee.data; packet.pointee.size = Int32(total)
                } else { allocFailed = true }
            }
        }

        #if DualLayerDolbyVision
        var result = DualLayerPacketResult(
            elPacket: elPacket, rpuData: rawRpu, convertedRpu: convertedRpu, rpuParams: rpuParams,
            isFEL: isFEL && !isMEL, isMEL: isMEL, success: !degraded && !allocFailed,
            usesPreviousMapping: usesPrevious, disableResidual: disableResidual)
        result.lazyBaseLayer = keepRpuBytes && convertedRpu != nil
        return result
        #else
        return DualLayerPacketResult(
            elPacket: elPacket, rpuData: rawRpu, convertedRpu: convertedRpu,
            isFEL: isFEL && !isMEL, isMEL: isMEL, success: !degraded && !allocFailed,
            usesPreviousMapping: usesPrevious, disableResidual: disableResidual)
        #endif
    }

    /// Rewrites the packet in place. A false result can still leave a rewritten
    /// packet with a rejected RPU removed. Keep a copy if the original is needed.
    public static func convertPacketToProfile81(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming = .lengthPrefixed(size: 4)) -> Bool {
        separateDualLayers(packet, framing: framing, extractEL: false, extractParams: false).success
    }

    static func convertPacketToProfile81KeepingMapping(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming, rewrite: ((OpaquePointer) -> Bool)?) -> Bool {
        separateDualLayers(packet, framing: framing, extractEL: false, extractParams: false, keepMapping: true, rpuRewrite: rewrite).success
    }

    static func withFirstRPU<T>(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming, _ body: (OpaquePointer) -> T?) -> T? {
        guard let data = packet.pointee.data, packet.pointee.size > 4 else { return nil }
        let rawPtr = UnsafePointer(data)
        var result: T?
        PacketNALPass.forEach(UnsafeBufferPointer(start: rawPtr, count: Int(packet.pointee.size)), framing: framing) { unit in
            let nal = rawPtr + unit.payloadRange.lowerBound
            guard (nal[0] >> 1) & 0x3F == nalTypeRPU,
                  let rpu = DoviRpuGuard.parse(nal, unit.payloadRange.count) else { return true }
            defer { dovi_rpu_free(rpu) }
            if let value = body(rpu) { result = value; return false }
            return true
        }
        return result
    }

    public static func enhancementLayerType(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming = .lengthPrefixed(size: 4)) -> String? {
        withFirstRPU(packet, framing: framing) { rpu -> String? in
            guard let hdr = dovi_rpu_get_header(rpu) else { return nil }
            defer { dovi_rpu_free_header(hdr) }
            return hdr.pointee.el_type.map { String(cString: $0) }
        }
    }
}

/// Carries the last seen Dolby Vision RPU onto RPU-less frames (measured 28 vs 696 frames / 30 s on Apple DV decoder).
struct DoviRpuGapFiller {
    enum Outcome: Equatable { case hasRPU, filled, untouched }

    let framing: VideoNALFraming
    private var carried: [UInt8] = []
    private var carrying = false
    private(set) var filledCount = 0

    init(framing: VideoNALFraming) { self.framing = framing }
    mutating func reset() { carrying = false }

    mutating func process(_ packet: UnsafeMutablePointer<AVPacket>, isKeyframe: Bool) -> Outcome {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return .untouched }
        let rawPtr = UnsafePointer(data)
        var found: (UnsafePointer<UInt8>, Int)?
        PacketNALPass.forEach(UnsafeBufferPointer(start: rawPtr, count: Int(packet.pointee.size)), framing: framing) { u in
            let nal = rawPtr + u.payloadRange.lowerBound
            if u.payloadRange.count >= 2, (nal[0] >> 1) & 0x3F == 62 { found = (nal, u.payloadRange.count) }
            return true
        }
        if let (nal, len) = found {
            carried.removeAll(keepingCapacity: true)
            if framing == .annexB {
                carried.append(0); carried.append(0); carried.append(0); carried.append(1)
                carried.append(contentsOf: UnsafeBufferPointer(start: nal, count: len)); carrying = true
            } else if framing == .lengthPrefixed(size: 4), len <= Int(UInt32.max) {
                let n = UInt32(len)
                carried.append(UInt8(n >> 24)); carried.append(UInt8((n >> 16) & 0xFF))
                carried.append(UInt8((n >> 8) & 0xFF)); carried.append(UInt8(n & 0xFF))
                carried.append(contentsOf: UnsafeBufferPointer(start: nal, count: len)); carrying = true
            } else { carrying = false }
            return .hasRPU
        }
        if isKeyframe { carrying = false }
        guard carrying, BluRayDolbyVisionLayers.append(carried, to: packet) else { return .untouched }
        filledCount += 1
        return .filled
    }
}
