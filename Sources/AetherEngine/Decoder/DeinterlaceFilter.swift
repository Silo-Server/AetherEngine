import Foundation
import Metal
import os
import AetherLibavfilter
import AetherLibavformat
import AetherLibavutil

/// Deinterlacer selection and cadence for the software-decode path.
struct DeinterlaceConfig: Sendable, Equatable {
    var mode: DeinterlaceMode = .auto
    var fieldRate: DeinterlaceFieldRate = .field
    var inverseTelecine = false
    var decomb = false
    var sourceFrameRate = SourceFrameRate()

    struct SourceFrameRate: Sendable, Equatable {
        var num: Int32 = 0, den: Int32 = 1
        var isKnown: Bool { num > 0 && den > 0 }
        var framesPerSecond: Double? { isKnown ? Double(num) / Double(den) : nil }

        init(num: Int32 = 0, den: Int32 = 1) { self.num = num; self.den = den }

        init(stream: UnsafeMutablePointer<AVStream>) {
            let avg = stream.pointee.avg_frame_rate
            let rate = avg.num > 0 && avg.den > 0 ? avg : stream.pointee.r_frame_rate
            guard rate.num > 0, rate.den > 0 else { self.init(); return }
            let fps = Double(rate.num) / Double(rate.den)
            if abs(fps - 30000.0 / 1001.0) < 0.01 { self.init(num: 30000, den: 1001) }
            else if abs(fps - 30) < 0.01 { self.init(num: 30, den: 1) }
            else { self.init(num: rate.num, den: rate.den) }
        }
    }
}

/// Persistent GPU/CPU deinterlace and inverse-telecine graph for software decode (serialized by owning decoder).
final class DeinterlaceFilter {
    enum Engine: String { case hardware, software }

    static let hardwareFilterNames = ["bwdif_videotoolbox", "yadif_videotoolbox"]
    static let decombFilterName = "bwdecomb_videotoolbox"
    static let decombFilterLinked: Bool = avfilter_get_by_name(decombFilterName) != nil
    static let decombDeviceSupported: Bool = MTLCreateSystemDefaultDevice().map { $0.supportsFamily(.apple7) || $0.supportsFamily(.mac2) } ?? false
    static var decombAvailable: Bool { decombFilterLinked && decombDeviceSupported }
    static let linkedHardwareFilters: [String] = hardwareFilterNames.filter { avfilter_get_by_name($0) != nil }
    static let inverseTelecineFiltersLinked: Bool = avfilter_get_by_name("fieldmatch") != nil && avfilter_get_by_name("decimate") != nil
    static let inverseTelecineFieldMatchOptions = "order=auto:combmatch=full"
    static let inverseTelecineFieldMatch = "fieldmatch=\(inverseTelecineFieldMatchOptions)"
    static let hardwareInverseTelecineFiltersLinked: Bool =
        avfilter_get_by_name("fieldmatch_videotoolbox") != nil && avfilter_get_by_name("decimate_videotoolbox") != nil
    static let maxGraphErrors = 3

    private static let backgroundState = OSAllocatedUnfairLock(initialState: false)
    static var appInBackground: Bool {
        get { backgroundState.withLock { $0 } }
        set { backgroundState.withLock { $0 = newValue } }
    }

    var config = DeinterlaceConfig()
    private(set) var engine: Engine?
    private(set) var outputTimeBase = AVRational(num: 0, den: 1)
    private(set) var failedHardwareFilters: Set<String> = []
    private(set) var builtInverseTelecine = false, graphBuilds = 0, builtInverseTelecineHardware = false, graphErrorCount = 0
    var hwInverseTelecineDisabled = false
    var isAppInBackground: () -> Bool = { DeinterlaceFilter.appInBackground }
    var isActive: Bool { graph != nil }

    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var srcCtx: UnsafeMutablePointer<AVFilterContext>?, sinkCtx: UnsafeMutablePointer<AVFilterContext>?
    private var hwDeviceRef: UnsafeMutablePointer<AVBufferRef>?
    private var width: Int32 = 0, height: Int32 = 0, pixFmt: Int32 = -1
    private var builtFilterName: String?, lastInverseTelecinePTS: Int64?
    private var loggedUnavailable = false, loggedDecombUnavailable = false, loggedInverseTelecineUnavailable = false
    private var hwDisabled = false, passthroughLatched = false

    static func hardwareCandidates(decomb: Bool, inverseTelecine: Bool, decombLinked: Bool,
                                   linked: [String], failed: Set<String>) -> [String] {
        ((decomb && !inverseTelecine && decombLinked ? [decombFilterName] : []) + linked).filter { !failed.contains($0) }
    }

    static func hardwareInverseTelecineAccepts(width: Int32, height: Int32, pixelFormat: Int32) -> Bool {
        guard let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)) else { return false }
        let d = desc.pointee
        return (d.flags & UInt64(AV_PIX_FMT_FLAG_HWACCEL)) == 0 && d.nb_components >= 3 && d.comp.0.depth == 8
            && d.log2_chroma_w == 1 && d.log2_chroma_h == 1 && height % 4 == 0 && width >= 32 && height >= 16
    }

    var activeDeinterlace: VideoDeinterlace? {
        guard let engine, let builtFilterName else { return nil }
        return VideoDeinterlace(filter: builtFilterName, isHardware: engine == .hardware,
                                fieldRate: engine == .hardware && !builtInverseTelecine ? config.fieldRate : .frame,
                                inverseTelecine: builtInverseTelecine, inverseTelecineIsHardware: builtInverseTelecineHardware)
    }

    private func inverseTelecineBuildable() -> Bool {
        guard config.inverseTelecine else { return false }
        let missing: String? = !Self.inverseTelecineFiltersLinked ? "no fieldmatch / decimate in the linked FFmpeg build"
            : (!config.sourceFrameRate.isKnown ? "the stream states no frame rate" : nil)
        guard let missing else { return true }
        if !loggedInverseTelecineUnavailable {
            loggedInverseTelecineUnavailable = true
            EngineLog.emitLazy("[Deinterlace] inverse telecine unavailable (\(missing)); deinterlacing instead (#853)", category: .swPlayback)
        }
        return false
    }

    static func prewarmHardwarePipeline() -> Bool {
        guard !linkedHardwareFilters.isEmpty, let frame = av_frame_alloc() else { return false }
        var ownedFrame: UnsafeMutablePointer<AVFrame>? = frame
        defer { av_frame_free(&ownedFrame) }
        frame.pointee.width = 64; frame.pointee.height = 64; frame.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        frame.pointee.pts = 0; frame.pointee.flags |= (1 << 3); frame.pointee.sample_aspect_ratio = AVRational(num: 1, den: 1)
        guard av_frame_get_buffer(frame, 0) >= 0 else { return false }

        let filter = DeinterlaceFilter(); filter.config = DeinterlaceConfig(mode: .auto, fieldRate: .field)
        defer { filter.teardown() }
        guard filter.ensureGraph(frame: frame, timeBase: AVRational(num: 1, den: 30)) else { return false }
        if filter.engine == .hardware, hardwareInverseTelecineFiltersLinked {
            let c = DeinterlaceFilter()
            c.config = DeinterlaceConfig(mode: .auto, fieldRate: .frame, inverseTelecine: true, sourceFrameRate: .init(num: 30000, den: 1001))
            _ = c.ensureGraph(frame: frame, timeBase: AVRational(num: 1001, den: 30000)); c.teardown()
        }
        if filter.engine == .hardware, decombAvailable {
            let d = DeinterlaceFilter()
            d.config = DeinterlaceConfig(mode: .auto, fieldRate: .field, decomb: true)
            _ = d.ensureGraph(frame: frame, timeBase: AVRational(num: 1, den: 30)); d.teardown()
        }
        return filter.engine == .hardware
    }

    func ensureGraph(frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational) -> Bool {
        if graph != nil, width == frame.pointee.width, height == frame.pointee.height, pixFmt == frame.pointee.format { return true }
        teardown()
        if passthroughLatched { return false }

        if config.mode == .auto, !hwDisabled, !isAppInBackground() {
            let inverseTelecine = inverseTelecineBuildable()
            if config.decomb, !inverseTelecine, !Self.decombAvailable, !loggedDecombUnavailable {
                loggedDecombUnavailable = true
                let why = Self.decombFilterLinked ? "this GPU has no SIMD reductions (Apple7 / Mac2 family)"
                    : "no \(Self.decombFilterName) in the linked FFmpeg build"
                EngineLog.emitLazy("[Deinterlace] decomb asked for, but \(why); the usual GPU deinterlacer runs instead (AE#1230)", category: .swPlayback)
            }
            let candidates = Self.hardwareCandidates(decomb: config.decomb, inverseTelecine: inverseTelecine,
                                                     decombLinked: Self.decombAvailable, linked: Self.linkedHardwareFilters, failed: failedHardwareFilters)
            if candidates.isEmpty, !loggedUnavailable, failedHardwareFilters.isEmpty {
                loggedUnavailable = true
                EngineLog.emitLazy("[Deinterlace] no GPU deinterlacer (\(Self.hardwareFilterNames.joined(separator: " / "))) in the linked FFmpeg build", category: .swPlayback)
            }
            for name in candidates {
                let triedGPUCadence = wantsHardwareInverseTelecine(frame: frame)
                if triedGPUCadence, buildGraph(frame: frame, timeBase: timeBase, engine: .hardware, hardwareFilter: name, inverseTelecineOnGPU: true) { return true }
                if buildGraph(frame: frame, timeBase: timeBase, engine: .hardware, hardwareFilter: name) {
                    if triedGPUCadence {
                        hwInverseTelecineDisabled = true
                        EngineLog.emitLazy("[Deinterlace] GPU inverse telecine filters failed to build; fieldmatch / decimate stay on the CPU (AE#1108)", category: .swPlayback)
                    }
                    return true
                }
                failedHardwareFilters.insert(name)
            }
            hwDisabled = true
            EngineLog.emitLazy("[Deinterlace] hardware graph unavailable; falling back to software", category: .swPlayback)
        }
        return buildGraph(frame: frame, timeBase: timeBase, engine: .software)
    }

    private func wantsHardwareInverseTelecine(frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        config.inverseTelecine && !hwInverseTelecineDisabled && Self.hardwareInverseTelecineFiltersLinked
            && Self.hardwareInverseTelecineAccepts(width: frame.pointee.width, height: frame.pointee.height, pixelFormat: frame.pointee.format)
            && inverseTelecineBuildable()
    }

    private func buildGraph(frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, engine wanted: Engine,
                            hardwareFilter: String? = nil, inverseTelecineOnGPU: Bool = false) -> Bool {
        let buildStart = DispatchTime.now()
        let swFilterName: String?
        switch wanted {
        case .hardware:
            guard hardwareFilter != nil, ensureHWDevice() else { return false }
            swFilterName = nil
        case .software:
            if avfilter_get_by_name("bwdif") != nil { swFilterName = "bwdif" }
            else if avfilter_get_by_name("yadif") != nil { swFilterName = "yadif" }
            else {
                if !loggedUnavailable {
                    loggedUnavailable = true
                    EngineLog.emitLazy("[Deinterlace] no bwdif/yadif in the linked FFmpeg build; rendering interlaced frames as-is", category: .swPlayback)
                }
                return false
            }
        }
        guard let g = avfilter_graph_alloc(), let bufferFilter = avfilter_get_by_name("buffer"),
              let sinkFilter = avfilter_get_by_name("buffersink") else { return false }
        var built = false, gOpt: UnsafeMutablePointer<AVFilterGraph>? = g
        defer { if !built { avfilter_graph_free(&gOpt) } }

        let sar = frame.pointee.sample_aspect_ratio, inverseTelecine = inverseTelecineBuildable()
        var args = "video_size=\(frame.pointee.width)x\(frame.pointee.height):pix_fmt=\(frame.pointee.format)"
            + ":time_base=\(timeBase.num)/\(timeBase.den):pixel_aspect=\(sar.num > 0 ? sar.num : 1)/\(sar.den > 0 ? sar.den : 1)"
        if frame.pointee.colorspace != AVCOL_SPC_UNSPECIFIED { args += ":colorspace=\(frame.pointee.colorspace.rawValue)" }
        if frame.pointee.color_range != AVCOL_RANGE_UNSPECIFIED { args += ":range=\(frame.pointee.color_range.rawValue)" }
        if inverseTelecine { args += ":frame_rate=\(config.sourceFrameRate.num)/\(config.sourceFrameRate.den)" }

        var src: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>?
        let srcRet = avfilter_graph_create_filter(&src, bufferFilter, "in", args, nil, g)
        let sinkRet = avfilter_graph_create_filter(&sink, sinkFilter, "out", nil, nil, g)
        guard srcRet >= 0, sinkRet >= 0, let srcC = src, let sinkC = sink else {
            EngineLog.emitLazy("[Deinterlace] create_filter failed src=\(srcRet) sink=\(sinkRet) args=\(args)", category: .swPlayback); return false
        }

        let chain: String
        switch wanted {
        case .hardware:
            let swFmt = (av_pix_fmt_desc_get(AVPixelFormat(rawValue: frame.pointee.format))?.pointee.comp.0.depth ?? 8) > 8 ? "p010le" : "nv12"
            let mode = config.fieldRate == .field && !inverseTelecine ? "send_field" : "send_frame"
            let deintOpts = "mode=\(mode):parity=auto:deint=interlaced", hwFilter = hardwareFilter ?? ""
            let gpuCadence = inverseTelecine && inverseTelecineOnGPU
            chain = gpuCadence
                ? "format=\(swFmt),hwupload,fieldmatch_videotoolbox=\(Self.inverseTelecineFieldMatchOptions),decimate_videotoolbox,\(hwFilter)=\(deintOpts)"
                : (inverseTelecine ? "\(Self.inverseTelecineFieldMatch),decimate," : "") + "format=\(swFmt),hwupload,\(hwFilter)=\(deintOpts)"
            guard let formatFilter = avfilter_get_by_name("format"), let uploadFilter = avfilter_get_by_name("hwupload"),
                  let deintFilter = avfilter_get_by_name(hwFilter), let dev = hwDeviceRef else { return false }
            var fmtCtx: UnsafeMutablePointer<AVFilterContext>?
            let fmtRet = avfilter_graph_create_filter(&fmtCtx, formatFilter, "fmt", "pix_fmts=\(swFmt)", nil, g)
            guard fmtRet >= 0, let fmtC = fmtCtx, let upC = avfilter_graph_alloc_filter(g, uploadFilter, "up"),
                  let deintC = avfilter_graph_alloc_filter(g, deintFilter, "deint") else {
                EngineLog.emitLazy("[Deinterlace] hw filter alloc failed fmt=\(fmtRet)", category: .swPlayback); return false
            }
            upC.pointee.hw_device_ctx = av_buffer_ref(dev); deintC.pointee.hw_device_ctx = av_buffer_ref(dev)
            let upInit = avfilter_init_str(upC, nil), deintInit = avfilter_init_str(deintC, deintOpts)
            guard upInit >= 0, deintInit >= 0 else {
                EngineLog.emitLazy("[Deinterlace] hw filter init failed hwupload=\(upInit) \(hwFilter)=\(deintInit)", category: .swPlayback); return false
            }
            var head = srcC, gpuTail = upC
            if gpuCadence { guard let d = linkCadenceFilters(after: upC, in: g, onGPU: true) else { return false }; gpuTail = d }
            else if inverseTelecine { guard let d = linkCadenceFilters(after: srcC, in: g, onGPU: false) else { return false }; head = d }
            guard avfilter_link(head, 0, fmtC, 0) >= 0, avfilter_link(fmtC, 0, upC, 0) >= 0,
                  avfilter_link(gpuTail, 0, deintC, 0) >= 0, avfilter_link(deintC, 0, sinkC, 0) >= 0 else {
                EngineLog.emitLazy("[Deinterlace] hw graph link failed", category: .swPlayback); return false
            }
        case .software:
            let deint = "\(swFilterName ?? "yadif")=mode=send_frame:parity=auto:deint=interlaced"
            chain = inverseTelecine ? "\(Self.inverseTelecineFieldMatch),\(deint),decimate" : deint
            let parseRet = FFmpegDecoderContext.parseFilterChain(chain, in: g, src: srcC, sink: sinkC)
            guard parseRet >= 0 else {
                EngineLog.emitLazy("[Deinterlace] parse_ptr failed ret=\(parseRet) chain=\(chain)", category: .swPlayback); return false
            }
        }
        let configRet = avfilter_graph_config(g, nil)
        guard configRet >= 0 else {
            EngineLog.emitLazy("[Deinterlace] graph_config failed ret=\(configRet) chain=\(chain)", category: .swPlayback); return false
        }

        built = true; graphBuilds &+= 1; graph = g; srcCtx = src; sinkCtx = sink; engine = wanted
        builtFilterName = wanted == .hardware ? hardwareFilter : swFilterName
        builtInverseTelecine = inverseTelecine
        builtInverseTelecineHardware = inverseTelecine && inverseTelecineOnGPU && wanted == .hardware
        lastInverseTelecinePTS = nil; outputTimeBase = av_buffersink_get_time_base(sink)
        width = frame.pointee.width; height = frame.pointee.height; pixFmt = frame.pointee.format
        let buildMs = Double(DispatchTime.now().uptimeNanoseconds - buildStart.uptimeNanoseconds) / 1e6
        EngineLog.emitLazy("[Deinterlace] engaged [\(wanted.rawValue)]: \(width)x\(height) pixFmt=\(pixFmt) (\(chain)) outTB=\(outputTimeBase.num)/\(outputTimeBase.den) built in \(String(format: "%.1f", buildMs))ms", category: .swPlayback)
        return true
    }

    private func linkCadenceFilters(after upstream: UnsafeMutablePointer<AVFilterContext>, in g: UnsafeMutablePointer<AVFilterGraph>,
                                    onGPU: Bool) -> UnsafeMutablePointer<AVFilterContext>? {
        let suffix = onGPU ? "_videotoolbox" : ""
        guard let mF = avfilter_get_by_name("fieldmatch" + suffix), let dF = avfilter_get_by_name("decimate" + suffix) else { return nil }
        var mCtx: UnsafeMutablePointer<AVFilterContext>?, dCtx: UnsafeMutablePointer<AVFilterContext>?
        let mRet = avfilter_graph_create_filter(&mCtx, mF, "match", Self.inverseTelecineFieldMatchOptions, nil, g)
        let dRet = avfilter_graph_create_filter(&dCtx, dF, "decimate", nil, nil, g)
        guard mRet >= 0, dRet >= 0, let mC = mCtx, let dC = dCtx,
              avfilter_link(upstream, 0, mC, 0) >= 0, avfilter_link(mC, 0, dC, 0) >= 0 else {
            EngineLog.emitLazy("[Deinterlace] inverse telecine filters failed fieldmatch\(suffix)=\(mRet) decimate\(suffix)=\(dRet)", category: .swPlayback)
            return nil
        }
        return dC
    }

    private func ensureHWDevice() -> Bool {
        if hwDeviceRef != nil { return true }
        let ret = av_hwdevice_ctx_create(&hwDeviceRef, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
        guard ret >= 0, hwDeviceRef != nil else {
            EngineLog.emitLazy("[Deinterlace] videotoolbox hwdevice create failed ret=\(ret)", category: .swPlayback); return false
        }
        return true
    }

    func push(_ frame: UnsafeMutablePointer<AVFrame>) -> Int32 {
        guard let src = srcCtx else { return -1 }
        let ret = av_buffersrc_add_frame_flags(src, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF))
        if ret >= 0, builtInverseTelecine, frame.pointee.pts != Int64.min { lastInverseTelecinePTS = frame.pointee.pts }
        return ret
    }

    func breaksInverseTelecineCadence(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational) -> Bool {
        guard builtInverseTelecine, let last = lastInverseTelecinePTS, frame.pointee.pts != Int64.min,
              let rate = config.sourceFrameRate.framesPerSecond, rate > 0, timeBase.num > 0, timeBase.den > 0 else { return false }
        let delta = Double(frame.pointee.pts - last) * Double(timeBase.num) / Double(timeBase.den)
        return delta > 1.75 / rate || delta < 0
    }

    func sendEndOfStream() -> Int32 { srcCtx.map { av_buffersrc_add_frame_flags($0, nil, 0) } ?? -1 }
    func pull(into out: UnsafeMutablePointer<AVFrame>) -> Int32 { sinkCtx.map { av_buffersink_get_frame($0, out) } ?? -1 }

    @discardableResult
    func noteGraphError(afterPull code: Int32) -> Bool {
        guard code < 0, code != FFmpegErr.eagain, code != FFmpegErr.eof else { return false }
        if engine == .hardware, isAppInBackground() {
            teardown()
            EngineLog.emitLazy("[Deinterlace] GPU graph stopped by the background (\(FFmpegErr.text(for: code))); software until the app is in the foreground", category: .swPlayback)
            return true
        }
        let wasHardware = engine == .hardware, wasGPUCadence = builtInverseTelecineHardware
        let wasDecomb = wasHardware && builtFilterName == Self.decombFilterName
        if !wasDecomb { graphErrorCount += 1 }
        teardown()
        if wasGPUCadence { hwInverseTelecineDisabled = true }
        else if wasDecomb { failedHardwareFilters.insert(Self.decombFilterName) }
        else if wasHardware { hwDisabled = true }
        if graphErrorCount >= Self.maxGraphErrors { passthroughLatched = true }
        EngineLog.emitLazy("[Deinterlace] graph error \(FFmpegErr.text(for: code)), graph dropped (\(graphErrorCount)/\(Self.maxGraphErrors))"
                       + (passthroughLatched ? "; rendering interlaced frames as-is from here" : ""), category: .swPlayback)
        return true
    }

    func teardown() {
        if graph != nil { avfilter_graph_free(&graph) }
        graph = nil; srcCtx = nil; sinkCtx = nil; engine = nil; builtFilterName = nil
        builtInverseTelecine = false; builtInverseTelecineHardware = false; lastInverseTelecinePTS = nil
        outputTimeBase = AVRational(num: 0, den: 1); width = 0; height = 0; pixFmt = -1
    }

    deinit { teardown(); if hwDeviceRef != nil { av_buffer_unref(&hwDeviceRef) } }
}

/// Per-window timing summary for active deinterlace/IVTC graphs (AE#1112).
struct DeinterlaceTimingWindow {
    static let statsInterval = 240
    static let maxFrameIntervalSeconds = 1.0

    struct Costs: Equatable {
        var decodeMs = 0.0, buildMs = 0.0, pushMs = 0.0, pullMs = 0.0, transferMs = 0.0, convertMs = 0.0
        var builds = 0, transfers = 0, converts = 0, outputs = 0
        var graphMs: Double { buildMs + pushMs + pullMs + transferMs + convertMs }

        static func += (lhs: inout Costs, rhs: Costs) {
            lhs.decodeMs += rhs.decodeMs; lhs.buildMs += rhs.buildMs; lhs.builds += rhs.builds
            lhs.pushMs += rhs.pushMs; lhs.pullMs += rhs.pullMs
            lhs.transferMs += rhs.transferMs; lhs.transfers += rhs.transfers
            lhs.convertMs += rhs.convertMs; lhs.converts += rhs.converts; lhs.outputs += rhs.outputs
        }
    }

    struct Report: Equatable {
        var label: String, framesIn = 0, costs = Costs(), maxMs = 0.0, inputIntervalMs: Double? = nil
        var framesOut: Int { costs.outputs }
        var heldMs: Double { costs.decodeMs + costs.graphMs }
        var outputIntervalMs: Double? {
            guard let inputIntervalMs, framesIn > 0, framesOut > 0 else { return nil }
            return inputIntervalMs * Double(framesIn) / Double(framesOut)
        }
        var logLine: String {
            let n = Double(max(framesIn, 1))
            func ms(_ v: Double) -> String { String(format: "%.2f ms", v / n) }
            var g = costs.builds > 0 ? "builds \(costs.builds) (\(String(format: "%.1f ms total", costs.buildMs))), " : ""
            g += "push \(ms(costs.pushMs)), pull \(ms(costs.pullMs))"
            if costs.transfers > 0 { g += ", transfer \(ms(costs.transferMs))" }
            if costs.converts > 0 { g += ", convert \(ms(costs.convertMs))" }
            var line = "[Deinterlace] timing: last \(framesIn) frames in, \(framesOut) out (\(label)): \(g) per input frame, max \(String(format: "%.2f ms", maxMs)); decode \(ms(costs.decodeMs)); decoder thread held \(ms(heldMs)) per input frame"
            if let i = inputIntervalMs, let o = outputIntervalMs { line += String(format: " against a %.1f ms input / %.1f ms output interval", i, o) }
            return line
        }
    }

    private var window: Report?, pending = Costs(), lastPTSSeconds: Double?, intervalSumSeconds = 0.0, intervalCount = 0

    mutating func addDecode(ms: Double) { pending.decodeMs += ms }
    mutating func addPush(ms: Double) { pending.pushMs += ms }
    mutating func addPull(ms: Double) { pending.pullMs += ms }
    mutating func addOutput() { pending.outputs += 1 }
    mutating func addBuild(ms: Double) { pending.buildMs += ms; pending.builds += 1 }
    mutating func addTransfer(ms: Double) { pending.transferMs += ms; pending.transfers += 1 }
    mutating func addConvert(ms: Double) { pending.convertMs += ms; pending.converts += 1 }
    mutating func discardPending() { pending = Costs() }
    mutating func noteDiscontinuity() { lastPTSSeconds = nil; pending = Costs() }

    mutating func finishInput(label: String, ptsSeconds: Double?) -> Report? {
        if window?.label != label { window = Report(label: label); lastPTSSeconds = nil; intervalSumSeconds = 0; intervalCount = 0 }
        guard var w = window else { return nil }
        w.framesIn += 1; w.costs += pending; w.maxMs = max(w.maxMs, pending.graphMs); pending = Costs()
        if let pts = ptsSeconds {
            if let last = lastPTSSeconds, pts - last > 0, pts - last < Self.maxFrameIntervalSeconds {
                intervalSumSeconds += pts - last; intervalCount += 1
            }
            lastPTSSeconds = pts
        }
        guard w.framesIn >= Self.statsInterval else { window = w; return nil }
        if intervalCount > 0 { w.inputIntervalMs = intervalSumSeconds / Double(intervalCount) * 1000 }
        window = Report(label: label); intervalSumSeconds = 0; intervalCount = 0
        return w
    }

    static func label(for deinterlace: VideoDeinterlace) -> String {
        "\(deinterlace.filter), inverse telecine \(!deinterlace.inverseTelecine ? "off" : (deinterlace.inverseTelecineIsHardware ? "GPU" : "CPU"))"
    }
}

/// Process-wide one-shot warm-up for Metal deinterlace pipelines.
final class DeinterlaceHardwareWarmup: @unchecked Sendable {
    enum Outcome: String, Sendable, Equatable { case ready, unavailable }
    typealias Operation = @Sendable () async -> Outcome
    static let shared = DeinterlaceHardwareWarmup { DeinterlaceFilter.prewarmHardwarePipeline() ? .ready : .unavailable }

    private let operation: Operation
    private let taskState = OSAllocatedUnfairLock<Task<Outcome, Never>?>(initialState: nil)
    init(operation: @escaping Operation) { self.operation = operation }

    func waitIfNeeded(for mode: DeinterlaceMode, sourceIsInterlaced: Bool) async -> Outcome? {
        guard mode == .auto, sourceIsInterlaced else { return nil }
        let task = taskState.withLock { existing -> Task<Outcome, Never> in
            if let existing { return existing }
            let op = operation
            let created = BlockingWork.detached(priority: .userInitiated) {
                let started = DispatchTime.now()
                EngineLog.emitLazy("[Deinterlace] hardware warm-up started", category: .swPlayback)
                let outcome = await op()
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
                EngineLog.emitLazy("[Deinterlace] hardware warm-up \(outcome.rawValue) after \(String(format: "%.3f", elapsed))s", category: .swPlayback)
                return outcome
            }
            existing = created; return created
        }
        return await task.value
    }
}
