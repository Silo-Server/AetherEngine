import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Bounds for the pre-playback dynamic HDR metadata scan (`AetherEngine.probe(url:detecting:)`).
public struct HDR10PlusDetectionOptions: Sendable, Equatable {
    public var maxPackets: Int
    public var maxBytes: Int64
    public var timeBudget: TimeInterval

    public init(maxPackets: Int = 32, maxBytes: Int64 = 16 * 1024 * 1024, timeBudget: TimeInterval = 2.0) {
        self.maxPackets = maxPackets; self.maxBytes = maxBytes; self.timeBudget = timeBudget
    }
}

struct HDR10PlusDetectionOutcome: Sendable, Equatable {
    enum StopReason: Sendable, Equatable { case noVideoTrack, found, packetCap, byteCap, timeCap, demuxEOF, demuxError }

    let stopReason: StopReason
    let packetsRead: Int
    let bytesRead: Int64
    let found: ProbeDetail
    let enhancementLayer: DolbyVisionEnhancementLayer?

    init(stopReason: StopReason, packetsRead: Int, bytesRead: Int64, found: ProbeDetail? = nil,
         enhancementLayer: DolbyVisionEnhancementLayer? = nil) {
        self.stopReason = stopReason; self.packetsRead = packetsRead; self.bytesRead = bytesRead
        self.found = found ?? (stopReason == .found ? .hdr10Plus : [])
        self.enhancementLayer = enhancementLayer
    }

    var carriesHDR10Plus: Bool { found.contains(.hdr10Plus) }
    var carriesHDRVivid: Bool { found.contains(.hdrVivid) }
}

/// Extra opt-in probe details that read past `avformat_find_stream_info`.
public struct ProbeDetail: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let atmos = ProbeDetail(rawValue: 1 << 0)
    public static let hdr10Plus = ProbeDetail(rawValue: 1 << 1)
    public static let hdrVivid = ProbeDetail(rawValue: 1 << 2)
    public static let dolbyVisionEnhancementLayer = ProbeDetail(rawValue: 1 << 3)
}

extension AetherEngine {
    nonisolated static func hdr10PlusScanCapReached(
        packetsRead: Int, bytesRead: Int64, elapsed: TimeInterval, options: HDR10PlusDetectionOptions
    ) -> HDR10PlusDetectionOutcome.StopReason? {
        if packetsRead >= options.maxPackets { return .packetCap }
        if bytesRead >= options.maxBytes { return .byteCap }
        if elapsed >= options.timeBudget { return .timeCap }
        return nil
    }

    nonisolated static func hdr10PlusInputByteBudget(maxBytes: Int64) -> Int64 {
        let (product, overflowed) = max(0, maxBytes).multipliedReportingOverflow(by: 4)
        return overflowed ? .max : max(product, 4 * 1024 * 1024)
    }

    nonisolated static func hdr10PlusForeignPacketFuse(maxPackets: Int) -> Int {
        let (product, overflowed) = maxPackets.multipliedReportingOverflow(by: foreignPacketFuseMultiplier)
        return overflowed ? Int.max : product
    }

    nonisolated static func hdr10PlusUpgradedFormat(_ detected: VideoFormat) -> VideoFormat {
        detected == .hdr10 ? .hdr10Plus : detected
    }

    /// Bounded packet scan for HDR10+, HDR Vivid, and/or DV P7 EL on `videoIndex` (runs before seek to reuse queued probe packets).
    nonisolated static func detectHDR10Plus(
        demuxer: Demuxer, videoIndex: Int32, options: HDR10PlusDetectionOptions,
        targets: ProbeDetail = .hdr10Plus, now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) -> HDR10PlusDetectionOutcome {
        var targets = targets.intersection([.hdr10Plus, .hdrVivid, .dolbyVisionEnhancementLayer])
        guard videoIndex >= 0, let stream = demuxer.stream(at: videoIndex),
              let codecpar = stream.pointee.codecpar, codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO else {
            return HDR10PlusDetectionOutcome(stopReason: .noVideoTrack, packetsRead: 0, bytesRead: 0)
        }

        demuxer.discardAllStreamsExcept([videoIndex])
        demuxer.beginInputByteBudget(hdr10PlusInputByteBudget(maxBytes: options.maxBytes))
        defer { demuxer.endInputByteBudget() }
        func readEnded(_ r: HDR10PlusDetectionOutcome.StopReason) -> HDR10PlusDetectionOutcome.StopReason {
            demuxer.inputByteBudgetExhausted ? .byteCap : r
        }

        let start = now()
        func elapsed() -> TimeInterval { Double(now() - start) / 1_000_000_000 }
        var packetsRead = 0, packetsSeen = 0, bytesRead: Int64 = 0, found: ProbeDetail = []
        var enhancementLayer: DolbyVisionEnhancementLayer?
        func outcome(_ r: HDR10PlusDetectionOutcome.StopReason) -> HDR10PlusDetectionOutcome {
            HDR10PlusDetectionOutcome(stopReason: r, packetsRead: packetsRead, bytesRead: bytesRead, found: found, enhancementLayer: enhancementLayer)
        }
        let fuse = hdr10PlusForeignPacketFuse(maxPackets: options.maxPackets)
        let rpuFraming = targets.contains(.dolbyVisionEnhancementLayer)
            ? A53SEIParser.nalFraming(codec: .hevc, extradata: codecpar.pointee.extradata, size: Int(codecpar.pointee.extradata_size))
            : .lengthPrefixed(size: 4)

        while true {
            if let cap = hdr10PlusScanCapReached(packetsRead: packetsRead, bytesRead: bytesRead, elapsed: elapsed(), options: options) {
                return outcome(cap)
            }
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try demuxer.readPacket() } catch { return outcome(readEnded(.demuxError)) }
            defer { if let packet { av_packet_unref(packet); av_packet_free_safe(packet) } }
            guard elapsed() < options.timeBudget else { return outcome(.timeCap) }
            guard let pkt = packet else { return outcome(readEnded(.demuxEOF)) }

            packetsSeen += 1
            if pkt.pointee.stream_index == videoIndex {
                let packetBytes = Int64(pkt.pointee.size)
                guard packetBytes >= 0 else { return outcome(.demuxError) }
                guard packetBytes <= options.maxBytes - bytesRead else { return outcome(.byteCap) }
                packetsRead += 1; bytesRead += packetBytes
                if targets.contains(.hdr10Plus), !found.contains(.hdr10Plus),
                   HDR10PlusMetadataScan.packetCarriesHDR10Plus(pkt, codecParameters: codecpar) { found.insert(.hdr10Plus) }
                if targets.contains(.hdrVivid), !found.contains(.hdrVivid),
                   HDRVividMetadataScan.packetCarriesHDRVivid(pkt, codecParameters: codecpar) { found.insert(.hdrVivid) }
                if targets.contains(.dolbyVisionEnhancementLayer), !found.contains(.dolbyVisionEnhancementLayer) {
                    if let layer = DoviRpuConverter.enhancementLayerType(pkt, framing: rpuFraming).flatMap(DolbyVisionEnhancementLayer.init(rawValue:)) {
                        enhancementLayer = layer; found.insert(.dolbyVisionEnhancementLayer)
                    } else if packetsRead >= DolbyVisionRecordAudit.auditPacketBudget {
                        targets.remove(.dolbyVisionEnhancementLayer)
                        if targets.isEmpty { return outcome(.packetCap) }
                    }
                }
            }
            if !targets.isEmpty, found.isSuperset(of: targets) { return outcome(.found) }
            guard elapsed() < options.timeBudget else { return outcome(.timeCap) }
            if packetsSeen >= fuse { return outcome(.packetCap) }
        }
    }
}
