import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Detects and composes separate-stream Dolby Vision Profile 7 sources (UHD Blu-ray dual PIDs or Matroska/MP4 dual tracks).
struct SeparateDolbyVisionLayers: Equatable {
    enum Carriage: Equatable { case transportPID, track }
    let base: Int32, enhancement: Int32, carriage: Carriage

    static func detect(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> SeparateDolbyVisionLayers? {
        if let pids = BluRayDolbyVisionLayers.detect(ctx) {
            return SeparateDolbyVisionLayers(base: pids.base, enhancement: pids.enhancement, carriage: .transportPID)
        }
        return detectTracks(ctx)
    }

    static func detectTracks(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> SeparateDolbyVisionLayers? {
        guard let name = ctx.pointee.iformat?.pointee.name else { return nil }
        let formats = String(cString: name).split(separator: ",").map(String.init)
        guard formats.contains(where: { ["matroska", "webm", "mov", "mp4"].contains($0) }) else { return nil }
        var bases: [Int32] = [], enhancements: [Int32] = [], unmarked: [Int32] = []
        for i in 0..<Int32(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[Int(i)], let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO, par.pointee.codec_id == AV_CODEC_ID_HEVC else { continue }
            guard let record = doviRecord(par) else { unmarked.append(i); continue }
            guard record.dv_profile == 7 else { continue }
            if record.el_present_flag != 0 && record.bl_present_flag == 0 { enhancements.append(i) }
            else if record.bl_present_flag != 0 { bases.append(i) }
        }
        if bases.isEmpty && enhancements.count == 1 { bases = unmarked }
        guard bases.count == 1, enhancements.count == 1,
              let b = ctx.pointee.streams[Int(bases[0])]?.pointee.codecpar,
              let e = ctx.pointee.streams[Int(enhancements[0])]?.pointee.codecpar,
              e.pointee.width > 0, e.pointee.height > 0,
              e.pointee.width <= b.pointee.width, e.pointee.height <= b.pointee.height else { return nil }
        return SeparateDolbyVisionLayers(base: bases[0], enhancement: enhancements[0], carriage: .track)
    }

    private static func doviRecord(_ par: UnsafeMutablePointer<AVCodecParameters>) -> AVDOVIDecoderConfigurationRecord? {
        let count = Int(par.pointee.nb_coded_side_data)
        guard count > 0, let side = par.pointee.coded_side_data else { return nil }
        for i in 0..<count where side[i].type == AV_PKT_DATA_DOVI_CONF {
            guard let raw = side[i].data, side[i].size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { continue }
            return raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
        }
        return nil
    }

    static func framing(of stream: UnsafeMutablePointer<AVStream>) -> VideoNALFraming {
        guard let par = stream.pointee.codecpar,
              let size = NALUnitChain.lengthPrefixSize(
                codecID: par.pointee.codec_id, extradata: par.pointee.extradata,
                extradataSize: Int(par.pointee.extradata_size)) else { return .annexB }
        return .lengthPrefixed(size: size)
    }

    static func canJoin(baseFraming: VideoNALFraming) -> Bool {
        if case .lengthPrefixed(let size) = baseFraming { return size == 4 }
        return true
    }

    @discardableResult
    static func declareSingleTrackProfile7(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        guard let codecpar = stream.pointee.codecpar else { return false }
        let par = codecpar.pointee
        for i in 0..<Int(par.nb_coded_side_data) where par.coded_side_data[i].type == AV_PKT_DATA_DOVI_CONF {
            guard let raw = par.coded_side_data[i].data,
                  par.coded_side_data[i].size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return false }
            raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                rec.pointee.dv_profile = 7; rec.pointee.rpu_present_flag = 1
                rec.pointee.el_present_flag = 1; rec.pointee.bl_present_flag = 1
                if rec.pointee.dv_bl_signal_compatibility_id == 0 { rec.pointee.dv_bl_signal_compatibility_id = 6 }
            }
            return true
        }
        return BluRayDolbyVisionLayers.declareProfile7(stream)
    }

    static func parameterSets(of stream: UnsafeMutablePointer<AVStream>) -> [[UInt8]] {
        guard let par = stream.pointee.codecpar, let ed = par.pointee.extradata, par.pointee.extradata_size > 0 else { return [] }
        let size = Int(par.pointee.extradata_size)
        let nals = ed[0] == 1 ? parseHVCCParameterSets(ed, size)
            : VideoConfigRecord.splitAnnexBNALs([UInt8](UnsafeBufferPointer(start: ed, count: size)))
        return nals.filter { ($0.first.map { (32...34).contains(Int(($0 >> 1) & 0x3F)) }) ?? false }
    }
}

/// Byte-level operations on split Dolby Vision access units (RPU extraction, IRAP check, single-track composition).
enum DolbyVisionLayerUnits {
    static func rpu(in data: UnsafeRawBufferPointer, framing: VideoNALFraming) -> [UInt8]? {
        if case .annexB = framing { return BluRayDolbyVisionLayers.rpu(inAnnexB: data) }
        guard let base = data.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var found: [UInt8]?
        A53SEIParser.forEachNAL(base, data.count, framing) { nal, len in
            guard found == nil, len > 2, (nal[0] >> 1) & 0x3F == 62 else { return }
            found = [0, 0, 1] + Array(UnsafeBufferPointer(start: nal, count: len))
        }
        return found
    }

    static func append(_ annexBRPU: [UInt8], to packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> Bool {
        switch framing {
        case .annexB: return BluRayDolbyVisionLayers.append(annexBRPU, to: packet)
        case .lengthPrefixed(let size):
            let nal = annexBRPU.dropFirst(3)
            var wire = [UInt8](repeating: 0, count: size), n = nal.count
            for k in stride(from: size - 1, through: 0, by: -1) { wire[k] = UInt8(n & 0xFF); n >>= 8 }
            guard n == 0 else { return false }
            return BluRayDolbyVisionLayers.append(wire + nal, to: packet)
        }
    }

    static func isIRAP(_ data: UnsafeRawBufferPointer, framing: VideoNALFraming) -> Bool {
        guard let base = data.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        var irap = false
        A53SEIParser.forEachNAL(base, data.count, framing) { nal, len in
            if len > 1, (16...23).contains(Int((nal[0] >> 1) & 0x3F)) { irap = true }
        }
        return irap
    }

    static func compose(
        base: UnsafeRawBufferPointer, baseFraming: VideoNALFraming,
        enhancement: UnsafeRawBufferPointer?, enhancementFraming: VideoNALFraming,
        parameterSets: [[UInt8]] = [], injectParameterSets: Bool = false
    ) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(base.count + (enhancement?.count ?? 0) + 64)
        func put(_ bytes: UnsafeBufferPointer<UInt8>, prefix: [UInt8] = []) {
            let n = bytes.count + prefix.count
            out.append(contentsOf: [UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
                                    UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
            out.append(contentsOf: prefix); out.append(contentsOf: bytes)
        }
        var baseRPU: UnsafeBufferPointer<UInt8>?
        if let b = base.baseAddress?.assumingMemoryBound(to: UInt8.self) {
            A53SEIParser.forEachNAL(b, base.count, baseFraming) { nal, len in
                if (nal[0] >> 1) & 0x3F == 62 { baseRPU = UnsafeBufferPointer(start: nal, count: len); return }
                put(UnsafeBufferPointer(start: nal, count: len))
            }
        }
        var enhancementRPU: UnsafeBufferPointer<UInt8>?
        if let enhancement, let e = enhancement.baseAddress?.assumingMemoryBound(to: UInt8.self) {
            var carriesPS = false
            A53SEIParser.forEachNAL(e, enhancement.count, enhancementFraming) { nal, len in
                let type = Int((nal[0] >> 1) & 0x3F)
                if type == 62 { enhancementRPU = UnsafeBufferPointer(start: nal, count: len); return }
                if (32...34).contains(type) { carriesPS = true }
            }
            if injectParameterSets, !carriesPS {
                for set in parameterSets { set.withUnsafeBufferPointer { put($0, prefix: [0x7E, 0x01]) } }
            }
            A53SEIParser.forEachNAL(e, enhancement.count, enhancementFraming) { nal, len in
                if (nal[0] >> 1) & 0x3F != 62 { put(UnsafeBufferPointer(start: nal, count: len), prefix: [0x7E, 0x01]) }
            }
        }
        if let rpu = enhancementRPU ?? baseRPU { put(rpu) }
        return out
    }
}
