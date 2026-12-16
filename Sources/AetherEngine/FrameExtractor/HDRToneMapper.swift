import Foundation
import AetherLibavfilter
import AetherLibavutil

/// Tone-maps a decoded HDR (PQ/HLG, BT.2020) AVFrame to SDR BT.709 RGBA via a reused zscale +
/// tonemap libavfilter graph. Caller owns the returned frame and must `av_frame_free` it.
final class HDRToneMapper: @unchecked Sendable {
    struct GraphKey: Equatable {
        let sourceWidth: Int32, sourceHeight: Int32, pixelFormat: Int32
        let colorspace: UInt32, range: UInt32, transfer: UInt32, primaries: UInt32
        let sarNum: Int32, sarDen: Int32, timeBaseNum: Int32, timeBaseDen: Int32
        let outputWidth: Int, outputHeight: Int, highQuality: Bool
    }

    private let lock = NSLock()
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var source: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>?
    private var key: GraphKey?, builtCount = 0
    var graphsBuilt: Int { lock.withLock { builtCount } }

    init() {}
    deinit { freeGraph() }

    func toneMap(frame: UnsafeMutablePointer<AVFrame>, targetWidth: Int, timeBase: AVRational,
                 sar: AVRational, highQuality: Bool = false) -> UnsafeMutablePointer<AVFrame>? {
        guard lock.try() else {
            return HDRToneMapper().toneMap(frame: frame, targetWidth: targetWidth, timeBase: timeBase, sar: sar, highQuality: highQuality)
        }
        defer { lock.unlock() }
        let srcW = Int(frame.pointee.width), srcH = Int(frame.pointee.height)
        guard srcW > 0, srcH > 0, targetWidth > 0 else { return nil }
        let (width, height) = FrameDecodeContext.displayDimensions(srcW: srcW, srcH: srcH, sar: sar, targetWidth: targetWidth)
        let wanted = GraphKey(
            sourceWidth: frame.pointee.width, sourceHeight: frame.pointee.height, pixelFormat: frame.pointee.format,
            colorspace: frame.pointee.colorspace.rawValue, range: frame.pointee.color_range.rawValue,
            transfer: frame.pointee.color_trc.rawValue, primaries: frame.pointee.color_primaries.rawValue,
            sarNum: sar.num > 0 ? sar.num : 1, sarDen: sar.den > 0 ? sar.den : 1,
            timeBaseNum: timeBase.num, timeBaseDen: timeBase.den, outputWidth: width, outputHeight: height, highQuality: highQuality)
        if key != wanted { freeGraph(); guard buildGraph(for: wanted) else { freeGraph(); return nil } }
        let addRet = av_buffersrc_add_frame_flags(source, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF))
        guard addRet >= 0 else { EngineLog.emitLazy("[HDRToneMap] add_frame failed ret=\(addRet)", category: .swPlayback); freeGraph(); return nil }
        guard let out = av_frame_alloc() else { freeGraph(); return nil }
        var outOpt: UnsafeMutablePointer<AVFrame>? = out
        let getRet = av_buffersink_get_frame(sink, out)
        guard getRet >= 0 else {
            EngineLog.emitLazy("[HDRToneMap] get_frame failed ret=\(getRet)", category: .swPlayback)
            av_frame_free(&outOpt); freeGraph(); return nil
        }
        return out
    }

    func reset() { lock.withLock { freeGraph() } }
    private func freeGraph() { if graph != nil { avfilter_graph_free(&graph) }; graph = nil; source = nil; sink = nil; key = nil }

    private func buildGraph(for key: GraphKey) -> Bool {
        guard let graph = avfilter_graph_alloc() else { return false }
        self.graph = graph; builtCount += 1
        guard let bufferFilter = avfilter_get_by_name("buffer"), let sinkFilter = avfilter_get_by_name("buffersink") else { return false }
        let args = "video_size=\(key.sourceWidth)x\(key.sourceHeight):pix_fmt=\(key.pixelFormat):time_base=\(key.timeBaseNum)/\(key.timeBaseDen):pixel_aspect=\(key.sarNum)/\(key.sarDen):colorspace=\(key.colorspace):range=\(key.range)"
        var srcCtx: UnsafeMutablePointer<AVFilterContext>?, sinkCtx: UnsafeMutablePointer<AVFilterContext>?
        let srcRet = avfilter_graph_create_filter(&srcCtx, bufferFilter, "in", args, nil, graph)
        let sinkRet = avfilter_graph_create_filter(&sinkCtx, sinkFilter, "out", nil, nil, graph)
        guard srcRet >= 0, sinkRet >= 0 else {
            EngineLog.emitLazy("[HDRToneMap] create_filter failed src=\(srcRet) sink=\(sinkRet) args=\(args)", category: .swPlayback); return false
        }
        let chain = "zscale=w=\(key.outputWidth):h=\(key.outputHeight):t=linear:npl=100:f=\(key.highQuality ? "bicubic" : "bilinear"),tonemap=tonemap=hable:desat=0,zscale=p=bt709:t=bt709:m=bt709:r=tv,format=pix_fmts=rgba"
        var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard let inp = inputs, let out = outputs else { return false }
        out.pointee.name = strdup("in"); out.pointee.filter_ctx = srcCtx; out.pointee.pad_idx = 0; out.pointee.next = nil
        inp.pointee.name = strdup("out"); inp.pointee.filter_ctx = sinkCtx; inp.pointee.pad_idx = 0; inp.pointee.next = nil
        let parseRet = avfilter_graph_parse_ptr(graph, chain, &inputs, &outputs, nil)
        guard parseRet >= 0 else { EngineLog.emitLazy("[HDRToneMap] parse_ptr failed ret=\(parseRet) chain=\(chain)", category: .swPlayback); return false }
        let configRet = avfilter_graph_config(graph, nil)
        guard configRet >= 0 else { EngineLog.emitLazy("[HDRToneMap] graph_config failed ret=\(configRet)", category: .swPlayback); return false }
        source = srcCtx; sink = sinkCtx; self.key = key
        return true
    }
}
