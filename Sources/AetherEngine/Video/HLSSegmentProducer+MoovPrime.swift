import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

// AE#222 / AE#366 audio moov prime: read-only search for one audio frame on .muxerFailed exit.
extension HLSSegmentProducer {
    func scanForAudioMoovPrimeFrame() -> [UInt8]? {
        guard let audio = audioConfig, audio.bridge == nil, sideAudioDemuxer == nil else { return nil }
        guard !audioMoovPrimeKnownUnobtainable else {
            EngineLog.emitLazy("[HLSSegmentProducer] AE#366 skipping the moov-prime search: this session already searched the whole source for an audio frame and found none", category: .session)
            markAudioMoovPrimeUnobtainable()
            return nil
        }
        let result = readForwardForAudioFrame(
            streamIndex: audio.sourceStreamIndex, byteCap: Self.moovPrimeScanByteCap,
            deadline: Date().addingTimeInterval(Self.moovPrimeScanTimeoutSeconds), label: "AE#222 prime scan")
        if let frame = result.frame { return frame }
        guard result.mayRetryElsewhere else { return nil }
        return huntAudioMoovPrimeFrameBySeeking(streamIndex: audio.sourceStreamIndex)
    }

    static func moovPrimeHuntPositions(durationSeconds: Double) -> [Double] {
        guard durationSeconds.isFinite, durationSeconds > 1 else { return [] }
        return moovPrimeHuntFractions.map { durationSeconds * $0 }
    }

    private func huntAudioMoovPrimeFrameBySeeking(streamIndex: Int32) -> [UInt8]? {
        guard !isLive else { return nil }
        let positions = Self.moovPrimeHuntPositions(durationSeconds: demuxer.duration)
        guard !positions.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(Self.moovPrimeHuntTimeoutSeconds)
        fieldJoiner?.reset()

        for target in positions {
            if checkShouldStop() || Date() > deadline { break }
            guard demuxer.seek(to: target) else {
                EngineLog.emitLazy("[HLSSegmentProducer] AE#366 prime hunt: seek to \(String(format: "%.1f", target))s failed; source is not seekable, giving up", category: .session)
                markAudioMoovPrimeUnobtainable()
                return nil
            }
            let result = readForwardForAudioFrame(
                streamIndex: streamIndex, byteCap: Self.moovPrimeHuntProbeByteCap, deadline: deadline,
                label: "AE#366 prime hunt at \(String(format: "%.1f", target))s")
            if let frame = result.frame { return frame }
            if !result.mayRetryElsewhere { return nil }
        }
        EngineLog.emitLazy("[HLSSegmentProducer] AE#366 prime hunt: no audio packet at any probe position; the selected track cannot prime the moov in this session", category: .session)
        markAudioMoovPrimeUnobtainable()
        return nil
    }

    private func markAudioMoovPrimeUnobtainable() {
        stateLock.lock(); _audioMoovPrimeUnobtainable = true; stateLock.unlock()
    }

    private func readForwardForAudioFrame(
        streamIndex: Int32, byteCap: Int, deadline: Date, label: String
    ) -> (frame: [UInt8]?, mayRetryElsewhere: Bool) {
        var bytesRead = 0
        var packetsRead = 0
        while true {
            if checkShouldStop() { return (nil, false) }
            if bytesRead >= byteCap || Date() > deadline {
                EngineLog.emitLazy("[HLSSegmentProducer] \(label) gave up after \(packetsRead) packet(s) / \(bytesRead / (1024 * 1024)) MiB without an audio packet", category: .session)
                return (nil, true)
            }
            let pkt: UnsafeMutablePointer<AVPacket>?
            do {
                pkt = try demuxer.readPacket()
            } catch {
                EngineLog.emitLazy("[HLSSegmentProducer] \(label) read failed: \(error)", category: .session)
                return (nil, false)
            }
            guard let packet = pkt else {
                EngineLog.emitLazy("[HLSSegmentProducer] \(label) hit EOF after \(packetsRead) packet(s) without an audio packet", category: .session)
                return (nil, true)
            }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            packetsRead += 1
            bytesRead += Int(max(packet.pointee.size, 0))
            guard packet.pointee.stream_index == streamIndex, packet.pointee.size > 0, let data = packet.pointee.data else { continue }
            let frame = [UInt8](UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
            EngineLog.emitLazy("[HLSSegmentProducer] \(label) captured a \(frame.count) B audio frame after \(packetsRead) packet(s) / \(bytesRead / (1024 * 1024)) MiB (srcDts=\(packet.pointee.dts))", category: .session)
            return (frame, true)
        }
    }
}
