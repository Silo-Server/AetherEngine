import Foundation
import AetherLibavcodec
import AetherLibavutil

/// AE#847: silence padding for early-ending audio tracks (reuses one pre-zeroed `AVFrame`).
enum AudioTailPadding {
    static let maxFillSeconds = 600.0
    enum Outcome { case packets([UnsafeMutablePointer<AVPacket>], encoder: String), unavailable(String) }
    enum StreamOutcome { case streamed(encoder: String, packets: Int), unavailable(String) }

    static func span(videoEnd: Double, audioEnd: Double?, segmentStart: Double) -> (start: Double, end: Double, capped: Bool)? {
        guard videoEnd.isFinite, segmentStart.isFinite else { return nil }
        let start = max(audioEnd ?? segmentStart, segmentStart)
        guard videoEnd - start > AetherEngine.endOfMediaEpsilonSeconds else { return nil }
        let capped = videoEnd - start > maxFillSeconds
        return (start, capped ? start + maxFillSeconds : videoEnd, capped)
    }

    static func frameCount(spanTicks: Int64, timeBase: AVRational, sampleRate: Int32, frameSize: Int32) -> Int {
        guard spanTicks > 0, timeBase.den > 0, sampleRate > 0, frameSize > 0 else { return 0 }
        return max(1, Int(av_rescale_q(spanTicks, timeBase, AVRational(num: 1, den: sampleRate)) / Int64(frameSize)))
    }

    static func aacIsLowComplexity(profile: Int32, extradata: [UInt8]) -> Bool {
        profile == AV_PROFILE_AAC_LOW || (profile == AV_PROFILE_UNKNOWN && (extradata.first.map { $0 >> 3 == 2 } ?? false))
    }

    static func silencePackets(codecpar: UnsafePointer<AVCodecParameters>, startTicks: Int64, endTicks: Int64, timeBase: AVRational) -> Outcome {
        var collected: [UnsafeMutablePointer<AVPacket>] = []
        switch streamSilence(codecpar: codecpar, startTicks: startTicks, endTicks: endTicks, timeBase: timeBase, write: { collected.append($0) }) {
        case .unavailable(let reason):
            for p in collected { var q: UnsafeMutablePointer<AVPacket>? = p; trackedPacketFree(&q) }
            return .unavailable(reason)
        case .streamed(let encoder, _): return .packets(collected, encoder: encoder)
        }
    }

    static func streamSilence(codecpar: UnsafePointer<AVCodecParameters>, startTicks: Int64, endTicks: Int64,
                              timeBase: AVRational, write: (UnsafeMutablePointer<AVPacket>) -> Void) -> StreamOutcome {
        let par = codecpar.pointee, codecID = par.codec_id
        if codecID == AV_CODEC_ID_AAC {
            let ext = par.extradata.map { Array(UnsafeBufferPointer(start: $0, count: Int(par.extradata_size))) } ?? []
            guard aacIsLowComplexity(profile: par.profile, extradata: ext) else { return .unavailable("AAC profile \(par.profile) is not Low Complexity") }
        }
        guard let codec = avcodec_find_encoder(codecID) else { return .unavailable("this FFmpeg build has no \(String(cString: avcodec_get_name(codecID))) encoder") }
        guard par.sample_rate > 0, par.ch_layout.nb_channels > 0 else { return .unavailable("the track declares no sample rate or channel count") }
        var encOpt = avcodec_alloc_context3(codec); defer { avcodec_free_context(&encOpt) }
        guard let enc = encOpt else { return .unavailable("encoder context allocation failed") }

        enc.pointee.sample_rate = par.sample_rate; enc.pointee.time_base = AVRational(num: 1, den: par.sample_rate)
        if codecID == AV_CODEC_ID_EAC3, par.ch_layout.nb_channels > 6 {
            // AE#1505: FFmpeg's encoder stops at 5.1, and Apple's decoder takes a 5.1 frame inside a 7.1 track.
            av_channel_layout_default(&enc.pointee.ch_layout, 6)
        } else if par.ch_layout.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&enc.pointee.ch_layout, par.ch_layout.nb_channels) }
        else { var l = par.ch_layout; guard av_channel_layout_copy(&enc.pointee.ch_layout, &l) >= 0 else { return .unavailable("channel layout copy failed") } }
        enc.pointee.bits_per_raw_sample = par.bits_per_raw_sample
        guard let format = sampleFormat(for: codec, bitsPerRawSample: par.bits_per_raw_sample) else { return .unavailable("the encoder lists no sample format") }
        enc.pointee.sample_fmt = format
        if par.bit_rate > 0, codecID == AV_CODEC_ID_AC3 || codecID == AV_CODEC_ID_EAC3 || codecID == AV_CODEC_ID_AAC {
            // A 7.1 track's rate covers two frames, more than one can hold.
            enc.pointee.bit_rate = codecID == AV_CODEC_ID_EAC3 ? min(par.bit_rate, 640_000) : par.bit_rate
        }
        if codecID == AV_CODEC_ID_ALAC, let fl = alacFrameLength(par) { enc.pointee.frame_size = fl }
        let openRet = avcodec_open2(enc, codec, nil)
        guard openRet >= 0 else { return .unavailable("avcodec_open2 refused the track's parameters (\(openRet))") }

        let frameSize = enc.pointee.frame_size > 0 ? enc.pointee.frame_size : 1024
        let frames = frameCount(spanTicks: endTicks - startTicks, timeBase: timeBase, sampleRate: par.sample_rate, frameSize: frameSize)
        let encoderName = String(cString: codec.pointee.name)
        guard frames > 0 else { return .streamed(encoder: encoderName, packets: 0) }

        let frameTicks = av_rescale_q(Int64(frameSize), AVRational(num: 1, den: par.sample_rate), timeBase)
        var emitted = 0
        func drain() {
            while emitted < frames, let pkt = trackedPacketAlloc() {
                guard avcodec_receive_packet(enc, pkt) >= 0 else { var p: UnsafeMutablePointer<AVPacket>? = pkt; trackedPacketFree(&p); return }
                let pts = startTicks + av_rescale_q(Int64(emitted) * Int64(frameSize), AVRational(num: 1, den: par.sample_rate), timeBase)
                pkt.pointee.pts = pts; pkt.pointee.dts = pts; pkt.pointee.duration = frameTicks; pkt.pointee.flags |= AV_PKT_FLAG_KEY
                emitted += 1; write(pkt)
            }
        }

        var frameOpt: UnsafeMutablePointer<AVFrame>? = av_frame_alloc(); defer { av_frame_free(&frameOpt) }
        guard let frame = frameOpt else { return .unavailable("frame allocation failed") }
        frame.pointee.format = format.rawValue; frame.pointee.nb_samples = frameSize; frame.pointee.sample_rate = par.sample_rate
        _ = av_channel_layout_copy(&frame.pointee.ch_layout, &enc.pointee.ch_layout)
        guard av_frame_get_buffer(frame, 0) >= 0 else { return .unavailable("frame buffer allocation failed") }
        _ = av_samples_set_silence(frame.pointee.extended_data, 0, frameSize, enc.pointee.ch_layout.nb_channels, format)

        for index in 0..<frames {
            if av_frame_is_writable(frame) == 0 {
                guard av_frame_make_writable(frame) >= 0 else { break }
                _ = av_samples_set_silence(frame.pointee.extended_data, 0, frameSize, enc.pointee.ch_layout.nb_channels, format)
            }
            frame.pointee.pts = Int64(index) * Int64(frameSize)
            guard avcodec_send_frame(enc, frame) >= 0 else { break }
            drain()
        }
        _ = avcodec_send_frame(enc, nil); drain()
        return .streamed(encoder: encoderName, packets: emitted)
    }

    static func alacFrameLength(_ par: AVCodecParameters) -> Int32? {
        guard let data = par.extradata else { return nil }
        let bytes = Array(UnsafeBufferPointer(start: data, count: Int(par.extradata_size)))
        let off = bytes.count >= 36 && bytes[4...7] == [0x61, 0x6C, 0x61, 0x63] ? 12 : 0
        guard bytes.count >= off + 4 else { return nil }
        let val = bytes[off..<off + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return val > 0 && val <= 16_384 ? Int32(val) : nil
    }

    private static func sampleFormat(for codec: UnsafePointer<AVCodec>, bitsPerRawSample: Int32) -> AVSampleFormat? {
        var configs: UnsafeRawPointer?, count: Int32 = 0
        guard avcodec_get_supported_config(nil, codec, AV_CODEC_CONFIG_SAMPLE_FORMAT, 0, &configs, &count) >= 0,
              let list = configs, count > 0 else { return nil }
        let formats = (0..<Int(count)).map { list.assumingMemoryBound(to: AVSampleFormat.self)[$0] }
        return formats.first { av_get_bytes_per_sample($0) == (bitsPerRawSample > 16 ? 4 : 2) } ?? formats.first
    }
}
