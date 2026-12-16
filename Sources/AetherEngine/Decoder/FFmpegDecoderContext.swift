import Foundation
import AetherLibavcodec
import AetherLibavfilter
import AetherLibavutil

/// Shared libavcodec context opener, decode-sample loop, filter-graph plumbing, and clear-key check.
enum FFmpegDecoderContext {
    static let maxVideoPixels: Int64 = 8192 * 8192
    static let maxSubtitlePixels: Int64 = 4096 * 4096
    enum Failure: Error, Equatable { case allocation, parameters(Int32), open(Int32) }

    static let softwareOnlyGetFormat: @convention(c) (UnsafeMutablePointer<AVCodecContext>?, UnsafePointer<AVPixelFormat>?) -> AVPixelFormat = { _, formats in
        guard let formats else { return AV_PIX_FMT_NONE }
        var i = 0
        while formats[i] != AV_PIX_FMT_NONE {
            if formats[i] != AV_PIX_FMT_VIDEOTOOLBOX { return formats[i] }
            i += 1
        }
        return AV_PIX_FMT_YUV420P
    }

    static func open(codec: UnsafePointer<AVCodec>, codecpar: UnsafePointer<AVCodecParameters>, maxPixels: Int64,
                     options: [String: String] = [:], configure: (UnsafeMutablePointer<AVCodecContext>) -> Void = { _ in }) throws -> UnsafeMutablePointer<AVCodecContext> {
        guard let ctx = avcodec_alloc_context3(codec) else { throw Failure.allocation }
        var owned: UnsafeMutablePointer<AVCodecContext>? = ctx
        let paramsRet = avcodec_parameters_to_context(ctx, codecpar)
        guard paramsRet >= 0 else { avcodec_free_context(&owned); throw Failure.parameters(paramsRet) }
        configure(ctx)
        let seeded = Int64(max(0, ctx.pointee.width)) * Int64(max(0, ctx.pointee.height))
        ctx.pointee.max_pixels = min(max(maxPixels, seeded), maxVideoPixels)
        var dict: OpaquePointer?
        for (k, v) in options { av_dict_set(&dict, k, v, 0) }
        let openRet = avcodec_open2(ctx, codec, &dict)
        av_dict_free(&dict)
        guard openRet >= 0 else { avcodec_free_context(&owned); throw Failure.open(openRet) }
        return ctx
    }

    static func sampleVideoFrames(
        demuxer: Demuxer, streamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>, skipLoopFilter: Bool,
        packetBudget: Int, deadline: Date, shouldContinue: () -> Bool, onFrame: (UnsafeMutablePointer<AVFrame>) -> Bool
    ) throws -> (packetsRead: Int, timedOut: Bool) {
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else { throw Failure.allocation }
        var ownedCtx: UnsafeMutablePointer<AVCodecContext>? = try open(
            codec: codec, codecpar: codecpar, maxPixels: maxVideoPixels, options: ["hwaccel": "none"]
        ) { ctx in
            ctx.pointee.get_format = softwareOnlyGetFormat
            if skipLoopFilter { ctx.pointee.skip_loop_filter = AVDISCARD_ALL }
            ctx.pointee.thread_count = Int32(min(4, ProcessInfo.processInfo.activeProcessorCount))
            ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
        }
        defer { avcodec_free_context(&ownedCtx) }
        guard let ctx = ownedCtx else { throw Failure.allocation }
        var ownedFrame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let f = ownedFrame else { throw Failure.open(-1) }
        defer { av_frame_free(&ownedFrame) }

        var stopped = false, packetsRead = 0
        func drain() {
            while !stopped, avcodec_receive_frame(ctx, f) >= 0 {
                let keep = onFrame(f); av_frame_unref(f); if !keep { stopped = true }
            }
        }
        while !stopped, shouldContinue(), packetsRead < packetBudget, Date() < deadline {
            guard let packet = try? demuxer.readPacket() else { break }
            packetsRead += 1
            defer { av_packet_unref(packet); av_packet_free_safe(packet) }
            guard packet.pointee.stream_index == streamIndex else { continue }
            if avcodec_send_packet(ctx, packet) == FFmpegErr.eagain { drain(); _ = avcodec_send_packet(ctx, packet) }
            drain()
        }
        let timedOut = Date() >= deadline
        // The read limit can leave frames buffered by frame threading. Only a decision
        // from onFrame (including telecine's frame ceiling) ends decoding immediately.
        if !stopped { _ = avcodec_send_packet(ctx, nil); drain() }
        return (packetsRead, timedOut)
    }

    static func parseFilterChain(_ chain: String, in graph: UnsafeMutablePointer<AVFilterGraph>,
                                 src: UnsafeMutablePointer<AVFilterContext>, sink: UnsafeMutablePointer<AVFilterContext>) -> Int32 {
        var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard let inp = inputs, let outp = outputs else { return -1 }
        outp.pointee.name = strdup("in"); outp.pointee.filter_ctx = src; outp.pointee.pad_idx = 0; outp.pointee.next = nil
        inp.pointee.name = strdup("out"); inp.pointee.filter_ctx = sink; inp.pointee.pad_idx = 0; inp.pointee.next = nil
        return avfilter_graph_parse_ptr(graph, chain, &inputs, &outputs, nil)
    }
}

/// AE#1180: verifies a CENC clear-key by decoding the first samples from a sync sample.
enum DecryptionKeyCheck {
    static let samplesPerStream = 4
    enum Verdict: Equatable { case decrypts, wrongKey(failures: Int), inconclusive }

    static func verdict(codecpar: UnsafePointer<AVCodecParameters>, packets: [UnsafeMutablePointer<AVPacket>]) -> Verdict {
        guard !packets.isEmpty, let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else { return .inconclusive }
        var ownedCtx: UnsafeMutablePointer<AVCodecContext>? = try? FFmpegDecoderContext.open(
            codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels, options: ["hwaccel": "none"]
        ) { ctx in ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat; ctx.pointee.thread_count = 1 }
        defer { avcodec_free_context(&ownedCtx) }
        guard let ctx = ownedCtx else { return .inconclusive }
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let f = frame else { return .inconclusive }
        defer { av_frame_free(&frame) }

        var clean = 0, failures = 0
        func drain() {
            while true {
                let ret = avcodec_receive_frame(ctx, f)
                if ret == FFmpegErr.eagain || ret == FFmpegErr.eof { return }
                if ret < 0 { failures += 1; return }
                if (f.pointee.flags & 1) != 0 || f.pointee.decode_error_flags != 0 { failures += 1 } else { clean += 1 }
                av_frame_unref(f)
            }
        }
        for packet in packets {
            var ret = avcodec_send_packet(ctx, packet)
            if ret == FFmpegErr.eagain { drain(); ret = avcodec_send_packet(ctx, packet) }
            if ret < 0 && ret != FFmpegErr.eagain { failures += 1 }
            drain()
        }
        _ = avcodec_send_packet(ctx, nil); drain()
        return failures > clean ? .wrongKey(failures: failures) : (clean > 0 ? .decrypts : .inconclusive)
    }
}
