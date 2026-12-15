import Foundation
import AetherLibavcodec
import Dovi

/// Per-frame Dolby Vision L1/L2 display metadata parsed by libdovi (`aetherctl dvsurvey`).
@_spi(Diagnostics)
public struct DoviRpuFrameSurvey: Sendable {
    public let frameIndex: Int, sceneRefresh: Bool
    public let l1MinPQ: UInt16, l1AvgPQ: UInt16, l1MaxPQ: UInt16
    public let l2Trims: [Trim]
    public let sourceMinPQ: UInt16, sourceMaxPQ: UInt16, payloadBytes: Int

    public struct Trim: Sendable {
        public let targetMaxPQ: UInt16, slope: UInt16, offset: UInt16, power: UInt16
        public let chromaWeight: UInt16, saturationGain: UInt16, msWeight: Int16
    }

    public var l1MaxNits: Double { DoviRpuSurvey.pqCodeToNits(l1MaxPQ) }
    public var l1AvgNits: Double { DoviRpuSurvey.pqCodeToNits(l1AvgPQ) }
    public var l1MinNits: Double { DoviRpuSurvey.pqCodeToNits(l1MinPQ) }
}

@_spi(Diagnostics)
public struct DoviRpuSurveyResult: Sendable {
    public let frames: [DoviRpuFrameSurvey], packetsProcessed: Int, rpuFailures: Int, enhancementLayerType: String?
    public var darkestFrame: DoviRpuFrameSurvey? { frames.min { $0.l1AvgPQ < $1.l1AvgPQ } }
    public var brightestFrame: DoviRpuFrameSurvey? { frames.max { $0.l1AvgPQ < $1.l1AvgPQ } }

    public var strongestPoison: (frame: DoviRpuFrameSurvey, deltaPQ: Int, dominantField: String)? {
        guard let m = medianL1 else { return nil }
        func deltas(_ f: DoviRpuFrameSurvey) -> (min: Int, max: Int, avg: Int) {
            (abs(Int(f.l1MinPQ) - Int(m.min)), abs(Int(f.l1MaxPQ) - Int(m.max)), abs(Int(f.l1AvgPQ) - Int(m.avg)))
        }
        func score(_ f: DoviRpuFrameSurvey) -> Int { let d = deltas(f); return d.min + d.max + d.avg }
        guard let pick = frames.max(by: { score($0) < score($1) }) else { return nil }
        let d = deltas(pick)
        let dominant = d.avg >= d.max && d.avg >= d.min ? "avg_pq" : (d.max >= d.min ? "max_pq" : "min_pq")
        return (pick, score(pick), dominant)
    }

    public var medianL1: (min: UInt16, max: UInt16, avg: UInt16)? {
        guard !frames.isEmpty else { return nil }
        func med(_ v: [UInt16]) -> UInt16 { v.sorted()[v.count / 2] }
        return (med(frames.map(\.l1MinPQ)), med(frames.map(\.l1MaxPQ)), med(frames.map(\.l1AvgPQ)))
    }
}

@_spi(Diagnostics)
public enum DoviRpuSurvey {
    public static func parse(nal: UnsafePointer<UInt8>, length: Int, frameIndex: Int) -> DoviRpuFrameSurvey? {
        guard let rpu = DoviRpuGuard.parse(nal, length) else { return nil }
        defer { dovi_rpu_free(rpu) }
        guard let out = DoviRpuConverter.convertedUnspec62(rpu) else { return nil }
        let payloadBytes = max(0, out.pointee.len - 2)
        dovi_data_free(out)
        guard let dm = dovi_rpu_get_vdr_dm_data(rpu) else { return nil }
        defer { dovi_rpu_free_vdr_dm_data(dm) }

        let l1 = dm.pointee.dm_data.level1?.pointee, l2 = dm.pointee.dm_data.level2
        let trims: [DoviRpuFrameSurvey.Trim] = l2.list.map { list in
            (0..<Int(l2.len)).compactMap { i in
                list[i].map { ptr in
                    let t = ptr.pointee
                    return DoviRpuFrameSurvey.Trim(targetMaxPQ: t.target_max_pq, slope: t.trim_slope, offset: t.trim_offset,
                                                   power: t.trim_power, chromaWeight: t.trim_chroma_weight,
                                                   saturationGain: t.trim_saturation_gain, msWeight: t.ms_weight)
                }
            }
        } ?? []
        return DoviRpuFrameSurvey(frameIndex: frameIndex, sceneRefresh: dm.pointee.scene_refresh_flag != 0,
                                  l1MinPQ: l1?.min_pq ?? 0, l1AvgPQ: l1?.avg_pq ?? 0, l1MaxPQ: l1?.max_pq ?? 0,
                                  l2Trims: trims, sourceMinPQ: dm.pointee.source_min_pq,
                                  sourceMaxPQ: dm.pointee.source_max_pq, payloadBytes: payloadBytes)
    }

    /// ST.2084 (PQ) EOTF on a 12-bit code value, in cd/m^2.
    public static func pqCodeToNits(_ code: UInt16) -> Double { BT2390ToneCurve.nits(pq: Double(code) / 4095.0) }
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static func doviRpuSurvey(url: URL, maxFrames: Int = 2000,
                                                 options: LoadOptions = .init()) throws -> DoviRpuSurveyResult {
        try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders) { video in
            var frames: [DoviRpuFrameSurvey] = [], packetsProcessed = 0, failures = 0, elType: String?
            if maxFrames > 0 {
                try video.forEachVideoPacket { packet in
                    packetsProcessed += 1
                    if elType == nil { elType = DoviRpuConverter.enhancementLayerType(packet) }
                    if let raw = DoviRpuConverter.separateDualLayers(packet, extractEL: false).rpuData {
                        let idx = frames.count
                        let parsed = raw.withUnsafeBufferPointer { b in
                            b.baseAddress.flatMap { DoviRpuSurvey.parse(nal: $0, length: b.count, frameIndex: idx) }
                        }
                        if let parsed { frames.append(parsed) } else { failures += 1 }
                    }
                    return frames.count < maxFrames
                }
            }
            return DoviRpuSurveyResult(frames: frames, packetsProcessed: packetsProcessed,
                                       rpuFailures: failures, enhancementLayerType: elType)
        }
    }
}
