import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Offline differential probe for raw demuxed video packet timestamps (#93).
public enum PacketTimingProbe {

    public enum ProbeError: Error, CustomStringConvertible, LocalizedError {
        case unknownProfile(String), noVideoStream
        public var description: String {
            switch self {
            case .unknownProfile(let n): return "unknown profile '\(n)' (expected playback | restartReopen | stillExtraction)"
            case .noVideoStream: return "source has no video stream"
            }
        }
        public var errorDescription: String? { description }
    }

    static func dtsDelta(_ dts: Int64, after last: Int64) -> Int64? {
        let (delta, overflow) = dts.subtractingReportingOverflow(last)
        return overflow ? nil : delta
    }

    public static func run(url: URL, seekSeconds: Double, packetCount: Int, profileName: String, sampleLines: Int = 48) throws -> String {
        let profile: DemuxerOpenProfile
        switch profileName {
        case "playback": profile = .playback
        case "restartReopen": profile = .restartReopen
        case "stillExtraction": profile = .stillExtraction
        default: throw ProbeError.unknownProfile(profileName)
        }
        let demuxer = Demuxer(), openStart = DispatchTime.now().uptimeNanoseconds
        try demuxer.open(url: url, profile: profile)
        defer { demuxer.close() }
        var out = "[PktDump] profile=\(profileName) open=\(String(format: "%.0f", Double(DispatchTime.now().uptimeNanoseconds - openStart) / 1e6))ms\n"
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx) else { throw ProbeError.noVideoStream }
        let tb = stream.pointee.time_base, avg = stream.pointee.avg_frame_rate, rfr = stream.pointee.r_frame_rate
        out += "[PktDump] stream[\(videoIdx)] tb=\(tb.num)/\(tb.den) avg_frame_rate=\(avg.num)/\(avg.den) "
            + "r_frame_rate=\(rfr.num)/\(rfr.den) codecpar.video_delay=\(stream.pointee.codecpar?.pointee.video_delay ?? -1)\n"
        if seekSeconds > 0 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            demuxer.seek(to: seekSeconds)
            out += "[PktDump] seek to \(String(format: "%.2f", seekSeconds))s took \(String(format: "%.0f", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6))ms\n"
        }

        var seen = 0, noptsDts = 0, noptsPts = 0, keys = 0, nonMono = 0, lastDts: Int64?
        var dtsHist: [Int64: Int] = [:], durHist: [Int64: Int] = [:], lines: [String] = []
        while seen < packetCount {
            var pkt: UnsafeMutablePointer<AVPacket>?
            do { pkt = try demuxer.readPacket() }
            catch { out += "[PktDump] readPacket threw after \(seen) video packets: \(error)\n"; break }
            guard let packet = pkt else { out += "[PktDump] EOF after \(seen) video packets\n"; break }
            defer { var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p) }
            guard Int32(videoIdx) == packet.pointee.stream_index else { continue }
            seen += 1
            let dts = packet.pointee.dts, pts = packet.pointee.pts, dur = packet.pointee.duration
            let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
            if dts == Int64.min { noptsDts += 1 }
            if pts == Int64.min { noptsPts += 1 }
            if isKey { keys += 1 }
            if dts != Int64.min {
                if let last = lastDts {
                    if let d = dtsDelta(dts, after: last) { dtsHist[d, default: 0] += 1; if d <= 0 { nonMono += 1 } }
                    else { nonMono += 1 }
                }
                lastDts = dts
            }
            durHist[dur, default: 0] += 1
            if lines.count < sampleLines {
                lines.append("  #\(String(format: "%03d", seen)) \(isKey ? "K" : ".") dts=\(dts == Int64.min ? "NOPTS" : "\(dts)") pts=\(pts == Int64.min ? "NOPTS" : "\(pts)") dur=\(dur)")
            }
        }
        func hist(_ h: [Int64: Int], _ label: String) -> String {
            "[PktDump] \(label): " + h.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)x\($0.value)" }.joined(separator: " ") + "\n"
        }
        out += "[PktDump] video packets=\(seen) keyframes=\(keys) NOPTS_dts=\(noptsDts) NOPTS_pts=\(noptsPts) nonMonotonicDts=\(nonMono)\n"
        return out + hist(dtsHist, "dts-delta histogram (delta x count)") + hist(durHist, "duration histogram (dur x count)") + lines.joined(separator: "\n") + "\n"
    }
}
