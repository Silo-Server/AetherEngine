import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Detects and folds UHD Blu-ray Dolby Vision dual-PID HEVC streams (base 0x1011, enhancement 0x1015).
struct BluRayDolbyVisionLayers {
    static let basePID: Int32 = 0x1011
    static let enhancementPID: Int32 = 0x1015
    let base: Int32, enhancement: Int32

    static func detect(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> BluRayDolbyVisionLayers? {
        guard let name = ctx.pointee.iformat?.pointee.name, String(cString: name) == "mpegts" else { return nil }
        var base: Int32?, enhancement: Int32?
        for i in 0..<Int32(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[Int(i)], let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO, par.pointee.codec_id == AV_CODEC_ID_HEVC else { continue }
            if stream.pointee.id == basePID { base = i }
            if stream.pointee.id == enhancementPID { enhancement = i }
        }
        guard let base, let enhancement else { return nil }
        return BluRayDolbyVisionLayers(base: base, enhancement: enhancement)
    }

    @discardableResult
    static func declareProfile7(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        guard let codecpar = stream.pointee.codecpar else { return false }
        let par = codecpar.pointee
        for i in 0..<Int(par.nb_coded_side_data) where par.coded_side_data[i].type == AV_PKT_DATA_DOVI_CONF { return false }
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        guard let item = av_packet_side_data_new(&codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
                                                 AV_PKT_DATA_DOVI_CONF, size, 0),
              let raw = item.pointee.data else { return false }
        memset(raw, 0, size)
        let rate = stream.pointee.avg_frame_rate.num > 0 && stream.pointee.avg_frame_rate.den > 0
            ? Double(stream.pointee.avg_frame_rate.num) / Double(stream.pointee.avg_frame_rate.den) : 24
        let lvl = level(width: Int(par.width), height: Int(par.height), fps: rate)
        raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
            rec.pointee.dv_version_major = 1; rec.pointee.dv_version_minor = 0; rec.pointee.dv_profile = 7
            rec.pointee.dv_level = UInt8(lvl); rec.pointee.rpu_present_flag = 1
            rec.pointee.el_present_flag = 1; rec.pointee.bl_present_flag = 1
            rec.pointee.dv_bl_signal_compatibility_id = 6
        }
        return true
    }

    static func level(width: Int, height: Int, fps: Double) -> Int {
        let rate = Double(width * height) * fps
        let limits: [Double] = [22_118_400, 27_648_000, 49_766_400, 62_208_000, 124_416_000, 199_065_600,
                                248_832_000, 398_131_200, 497_664_000, 995_328_000, 995_328_000, 1_990_656_000, 3_981_312_000]
        for (i, limit) in limits.enumerated() where rate <= limit * 1.001 { return i + 1 }
        return limits.count
    }

    static func rpu(inAnnexB data: UnsafeRawBufferPointer) -> [UInt8]? {
        let bytes = data.bindMemory(to: UInt8.self)
        for range in AnnexB.nalRanges(data) where (bytes[range.lowerBound] >> 1) & 0x3F == 62 {
            return range.count > 2 ? [0, 0, 1] + Array(bytes[range]) : nil
        }
        return nil
    }

    static func append(_ rpu: [UInt8], to packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        let old = Int(packet.pointee.size)
        guard av_grow_packet(packet, Int32(rpu.count)) >= 0, let data = packet.pointee.data else { return false }
        rpu.withUnsafeBufferPointer { (data + old).update(from: $0.baseAddress!, count: rpu.count) }
        return true
    }
}

/// Pairs each base-layer picture with its matching enhancement RPU by PTS within `tolerance`.
struct DolbyVisionLayerPairing<Unit> {
    static var holdLimit: Int { 128 }
    static var holdSpan: Int64 { 2_000_000 }
    let tolerance: Int64
    private var held: [(unit: Unit, pts: Int64, ready: Bool)] = []
    private var earlyRPUs: [(pts: Int64, rpu: [UInt8])] = []

    init(tolerance: Int64 = 0) { self.tolerance = tolerance }
    var heldCount: Int { held.count }

    private func spanExceeded(_ headPTS: Int64) -> Bool {
        guard headPTS != Int64.min, let last = held.last?.pts, last != Int64.min else { return false }
        let (d, overflow) = last.subtractingReportingOverflow(headPTS)
        return !overflow && d > Self.holdSpan
    }

    private func same(_ a: Int64, _ b: Int64) -> Bool {
        guard a != Int64.min, b != Int64.min else { return false }
        let (d, overflow) = a.subtractingReportingOverflow(b)
        return !overflow && d.magnitude <= tolerance.magnitude
    }

    mutating func addBase(_ unit: Unit, pts: Int64, attach: (Unit, [UInt8]) -> Bool) {
        let ready = earlyRPUs.firstIndex(where: { same($0.pts, pts) }).map { attach(unit, earlyRPUs.remove(at: $0).rpu) } ?? false
        held.append((unit, pts, ready))
    }

    mutating func addRPU(_ rpu: [UInt8], pts: Int64, attach: (Unit, [UInt8]) -> Bool) {
        if let i = held.firstIndex(where: { !$0.ready && same($0.pts, pts) }) {
            held[i].ready = attach(held[i].unit, rpu); return
        }
        if earlyRPUs.count >= Self.holdLimit * 2, let oldest = earlyRPUs.indices.min(by: { earlyRPUs[$0].pts < earlyRPUs[$1].pts }) {
            earlyRPUs.remove(at: oldest)
        }
        earlyRPUs.append((pts, rpu))
    }

    mutating func release(atEnd: Bool = false) -> (unit: Unit, paired: Bool)? {
        guard let head = held.first, head.ready || atEnd || held.count > Self.holdLimit || spanExceeded(head.pts) else { return nil }
        held.removeFirst()
        return (head.unit, head.ready)
    }

    mutating func drain() -> [Unit] { defer { held = []; earlyRPUs = [] }; return held.map(\.unit) }
}
