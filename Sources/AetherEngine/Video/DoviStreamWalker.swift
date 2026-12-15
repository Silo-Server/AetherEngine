import Foundation
import CoreMedia
import CoreVideo
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import Dovi

/// Shared demux, keyframe-seek, HEVC parameter-set, RPU-guard, and hardware-decode scaffolding for Dolby Vision probes.
enum DoviStreamWalker {

    struct VideoStream {
        let demuxer: Demuxer, videoIndex: Int, stream: UnsafeMutablePointer<AVStream>
        var timeBase: AVRational { stream.pointee.time_base }

        var extradata: (ptr: UnsafePointer<UInt8>?, size: Int) {
            guard let cp = stream.pointee.codecpar, let ed = cp.pointee.extradata, cp.pointee.extradata_size > 0 else { return (nil, 0) }
            return (UnsafePointer(ed), Int(cp.pointee.extradata_size))
        }

        var hevcFraming: VideoNALFraming {
            let ed = extradata
            return A53SEIParser.nalFraming(codec: .hevc, extradata: ed.ptr, size: ed.size)
        }

        func forEachVideoPacket(swallowReadError: Bool = true, _ body: (UnsafeMutablePointer<AVPacket>) throws -> Bool) throws {
            while true {
                let maybePacket: UnsafeMutablePointer<AVPacket>?
                if swallowReadError { do { maybePacket = try demuxer.readPacket() } catch { break } }
                else { maybePacket = try demuxer.readPacket() }
                guard let packet = maybePacket else { break }
                defer { DoviStreamWalker.freePacket(packet) }
                guard packet.pointee.stream_index == Int32(videoIndex) else { continue }
                if try !body(packet) { break }
            }
        }

        func seekKeyframe(at seconds: Double, maxPackets: Int = 64) -> UnsafeMutablePointer<AVPacket>? {
            guard demuxer.seek(to: seconds) else { return nil }
            for _ in 0..<maxPackets {
                guard let p = (try? demuxer.readPacket()) ?? nil else { break }
                if p.pointee.stream_index == Int32(videoIndex), p.pointee.flags & AV_PKT_FLAG_KEY != 0 { return p }
                DoviStreamWalker.freePacket(p)
            }
            return nil
        }
    }

    static func withVideoStream<T>(url: URL, headers: [String: String], profile: DemuxerOpenProfile = .playback,
                                   _ body: (VideoStream) throws -> T) throws -> T {
        try withOptionalVideoStream(url: url, headers: headers, profile: profile) { video in
            guard let video else { throw AetherEngineError.noVideoStream }
            return try body(video)
        }
    }

    static func withOptionalVideoStream<T>(url: URL, headers: [String: String], profile: DemuxerOpenProfile = .playback,
                                           _ body: (VideoStream?) throws -> T) throws -> T {
        let demuxer = Demuxer(); defer { demuxer.close() }
        try demuxer.open(url: url, extraHeaders: headers, profile: profile)
        let idx = demuxer.videoStreamIndex
        let video = idx >= 0 ? demuxer.stream(at: idx).map { VideoStream(demuxer: demuxer, videoIndex: idx, stream: $0) } : nil
        return try body(video)
    }

    static func freePacket(_ packet: UnsafeMutablePointer<AVPacket>?) { var opt = packet; trackedPacketFree(&opt) }
    static func packetPTS(_ packet: UnsafeMutablePointer<AVPacket>) -> Int64 { packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts }

    static func withParsedRpu<T>(_ raw: [UInt8], minBytes: Int = 1, _ body: (OpaquePointer) -> T?) -> T? {
        raw.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, buf.count >= minBytes, let rpu = DoviRpuGuard.parse(base, buf.count) else { return nil }
            defer { dovi_rpu_free(rpu) }
            return body(rpu)
        }
    }

    /// Extracts HEVC VPS/SPS/PPS (NAL types 32..34), returning nil unless all three kinds are present.
    static func hevcParameterSets(in packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming = .lengthPrefixed(size: 4),
                                  keepAllDistinct: Bool = false) -> [[UInt8]]? {
        guard let data = packet.pointee.data else { return nil }
        var sets: [[[UInt8]]] = [[], [], []]
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
            let kind = Int((nal[0] >> 1) & 0x3F) - 32
            guard (0...2).contains(kind) else { return }
            let bytes = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            if keepAllDistinct { if !sets[kind].contains(bytes) { sets[kind].append(bytes) } } else { sets[kind] = [bytes] }
        }
        return sets.allSatisfy({ !$0.isEmpty }) ? sets.flatMap { $0 } : nil
    }

    final class FrameSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        func set(_ b: CVPixelBuffer) { lock.withLock { buffer = b } }
        var value: CVPixelBuffer? { lock.withLock { buffer } }
        func take() -> CVPixelBuffer? { lock.withLock { defer { buffer = nil }; return buffer } }
    }

    static func openDecoder(parameterSets: [[UInt8]], timeBase: AVRational, appliesMetadata: Bool = true,
                            logsOpen: Bool = true, onFrame: @escaping DecodedFrameHandler) throws -> HardwareVideoDecoder {
        let decoder = HardwareVideoDecoder(); decoder.appliesOutputMetadata = appliesMetadata; decoder.logsOpen = logsOpen
        try decoder.open(parameterSets: parameterSets, timeBase: timeBase, onFrame: onFrame)
        return decoder
    }

    static func openEnhancementDecoder(from el: UnsafeMutablePointer<AVPacket>, timeBase: AVRational,
                                       appliesMetadata: Bool = true, logsOpen: Bool = true,
                                       onFrame: @escaping DecodedFrameHandler) throws -> HardwareVideoDecoder? {
        guard let sets = hevcParameterSets(in: el) else { return nil }
        return try openDecoder(parameterSets: sets, timeBase: timeBase, appliesMetadata: appliesMetadata,
                               logsOpen: logsOpen, onFrame: onFrame)
    }

    #if DualLayerDolbyVision
    static func parseRpuWithL1(_ raw: [UInt8]) -> (params: DoviMetalParams, avgPQ: UInt16, maxPQ: UInt16)? {
        withParsedRpu(raw) { rpu in
            guard let params = DoviFelComposer.parseRpuParameters(rpu: rpu) else { return nil }
            var avgPQ: UInt16 = 0, maxPQ: UInt16 = 0
            if let dm = dovi_rpu_get_vdr_dm_data(rpu) {
                if let l1 = dm.pointee.dm_data.level1 { avgPQ = l1.pointee.avg_pq; maxPQ = l1.pointee.max_pq }
                dovi_rpu_free_vdr_dm_data(dm)
            }
            return (params, avgPQ, maxPQ)
        }
    }

    static func parseParams(_ raw: [UInt8]) -> DoviMetalParams? {
        withParsedRpu(raw) { DoviFelComposer.parseRpuParameters(rpu: $0) }
    }
    #endif
}
