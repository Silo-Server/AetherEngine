import Foundation
import CoreGraphics
import Compression
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// When a decoded subtitle event ends, as an offset from its packet's timestamp.
enum SubtitleEventEnd {
    static let openEndedFallbackSeconds = 5.0

    /// AE#1254: zero-duration ASS/SSA events (karaoke templates) last no time and are dropped.
    static func isZeroLengthEvent(endDisplayTimeMs: UInt32, packetDuration: Int64, codecID: AVCodecID) -> Bool {
        endDisplayTimeMs == 0 && packetDuration <= 0 && SubtitleCodecSession.isASSCodec(codecID)
    }

    static func offset(
        endDisplayTimeMs: UInt32, packetDuration: Int64, timeBaseSeconds: Double, startOffset: Double, codecID: AVCodecID
    ) -> Double {
        if endDisplayTimeMs > 0 { return Double(endDisplayTimeMs) / 1000.0 }
        if packetDuration > 0 { return Double(packetDuration) * timeBaseSeconds }
        return isZeroLengthEvent(endDisplayTimeMs: endDisplayTimeMs, packetDuration: packetDuration, codecID: codecID)
            ? startOffset : openEndedFallbackSeconds
    }

    static func logFirstDrop(at seconds: Double, path: String) {
        EngineLog.emit("[AetherEngine] AE#1254: \(path) ASS event at \(String(format: "%.3f", seconds)) s "
            + "has no duration, dropped as zero-length (logged once per decoder)", category: .engine)
    }
}

/// Shared FFmpeg subtitle codec context, extradata parser, charset re-encoder, and rect extractor.
final class SubtitleCodecSession {
    struct TextOutput {
        var lines: [String] = [], styledBodies: [SubtitleCue.Body] = [], placement: SubtitleTextPlacement?
        var mergedText: String? { SubtitleCodecSession.mergedText(lines) }
    }
    struct Extracted { var main = TextOutput(), plain = TextOutput(), images: [SubtitleImage] = [] }

    let codecCtx: UnsafeMutablePointer<AVCodecContext>
    let codecID: AVCodecID, keepMarkup: Bool, assPlayRes: CGSize, assHeader: String?, headerEvents: [ASSHeaderEvent]
    var textReader: SubtitleTextCharset.Reader
    private var loggedZeroLengthDrop = false

    static func isASSCodec(_ id: AVCodecID) -> Bool { id == AV_CODEC_ID_ASS || id == AV_CODEC_ID_SSA }

    static func mergedText(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        let s = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    init(codecpar: UnsafePointer<AVCodecParameters>, preserveASSMarkup: Bool, splitHeaderEvents: Bool,
         language: String?, options: [String: String] = [:],
         configure: (UnsafeMutablePointer<AVCodecContext>) -> Void = { _ in }) throws {
        let id = codecpar.pointee.codec_id
        guard let codec = avcodec_find_decoder(id) else { throw SubtitleDecoderError.noDecoder }
        let isASS = Self.isASSCodec(id), keepMarkup = preserveASSMarkup && isASS
        var playRes = SubtitleRectText.defaultASSPlayRes, assHeader: String?, headerEvents: [ASSHeaderEvent] = []
        if let extra = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            let buf = UnsafeBufferPointer(start: extra, count: Int(codecpar.pointee.extradata_size))
            // Strip NUL bytes: extradata is often NUL-terminated and libass stops at the first NUL.
            var header = String(bytes: buf, encoding: .utf8)?.replacingOccurrences(of: "\0", with: "")
            if isASS, splitHeaderEvents, let text = header { (header, headerEvents) = ASSHeaderEvents.split(text) }
            if keepMarkup { assHeader = header }
            if let d = SubtitleRectText.playRes(fromASSHeader: header ?? String(decoding: buf, as: UTF8.self)) { playRes = d }
        }
        let ctx: UnsafeMutablePointer<AVCodecContext>
        do {
            ctx = try FFmpegDecoderContext.open(codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxSubtitlePixels,
                                                options: options, configure: configure)
        } catch FFmpegDecoderContext.Failure.allocation { throw SubtitleDecoderError.codecOpenFailed(code: -1) }
        catch FFmpegDecoderContext.Failure.parameters(let c), FFmpegDecoderContext.Failure.open(let c) {
            throw SubtitleDecoderError.codecOpenFailed(code: c)
        }
        self.codecCtx = ctx; self.codecID = id; self.keepMarkup = keepMarkup
        self.assPlayRes = playRes; self.assHeader = assHeader; self.headerEvents = headerEvents
        self.textReader = SubtitleTextCharset.Reader(language: language)
    }

    deinit { var local: UnsafeMutablePointer<AVCodecContext>? = codecCtx; avcodec_free_context(&local) }

    func decodeTextPacket(_ pkt: UnsafeMutablePointer<AVPacket>, sub: UnsafeMutablePointer<AVSubtitle>,
                          gotSub: UnsafeMutablePointer<Int32>) -> Int32 {
        if let utf8 = textReader.reencodedPayload(of: pkt, codecID: codecID) {
            return SubtitleTextCharset.decode(utf8, as: pkt, ctx: codecCtx, sub: sub, gotSub: gotSub)
        }
        return avcodec_decode_subtitle2(codecCtx, sub, gotSub, pkt)
    }

    func timing(packet: UnsafePointer<AVPacket>, sub: AVSubtitle, tbSec: Double, path: String) -> (Double, Double, Double) {
        let pktPTS = packet.pointee.pts == Int64.min ? 0.0 : Double(packet.pointee.pts) * tbSec
        let startOff = Double(sub.start_display_time) / 1000.0
        var endOff = SubtitleEventEnd.offset(endDisplayTimeMs: sub.end_display_time, packetDuration: packet.pointee.duration,
                                             timeBaseSeconds: tbSec, startOffset: startOff, codecID: codecID)
        if !loggedZeroLengthDrop, SubtitleEventEnd.isZeroLengthEvent(
            endDisplayTimeMs: sub.end_display_time, packetDuration: packet.pointee.duration, codecID: codecID) {
            loggedZeroLengthDrop = true; SubtitleEventEnd.logFirstDrop(at: pktPTS + startOff, path: path)
        }
        // #107: libzvbi emits teletext open-ended (u32 max); textTrimAt closes it on the next event.
        if codecID == AV_CODEC_ID_DVB_TELETEXT, endOff > 120 { endOff = 120 }
        return (pktPTS, pktPTS + startOff, pktPTS + endOff)
    }

    private func appendPlain(of rect: UnsafeMutablePointer<AVSubtitleRect>, into out: inout TextOutput) {
        if let assLine = SubtitleRectText.rawASSLine(for: rect),
           let parsed = SubtitleRectText.styledBody(fromASSEventLine: assLine, playRes: assPlayRes) {
            out.placement = out.placement ?? parsed.placement
            if case .text(let t) = parsed.body { out.lines.append(t) } else { out.styledBodies.append(parsed.body) }
        } else if let text = SubtitleRectText.plainText(for: rect) { out.lines.append(text) }
    }

    func extractRects(from sub: AVSubtitle, packet: UnsafePointer<AVPacket>, alsoPlainText: Bool = false,
                      videoWidth: Int, videoHeight: Int, reportedCanvas: CGSize? = nil, pqPalette: Bool = false) -> Extracted {
        var out = Extracted()
        let isTeletext = codecID == AV_CODEC_ID_DVB_TELETEXT
        if sub.num_rects > 0, let rects = sub.rects {
            for i in 0..<Int(sub.num_rects) {
                guard let rect = rects[i] else { continue }
                if rect.pointee.type == SUBTITLE_BITMAP {
                    if let img = EmbeddedSubtitleDecoder.imageForSubtitleRect(
                        rect, videoWidth: videoWidth, videoHeight: videoHeight,
                        reportedCanvas: reportedCanvas, pqPalette: pqPalette) { out.images.append(img) }
                } else if isTeletext, let assLine = SubtitleRectText.rawASSLine(for: rect) {
                    if let parsed = SubtitleRectText.teletextBody(fromASSEventLine: assLine, playRes: assPlayRes) {
                        out.main.styledBodies.append(parsed.body); out.main.placement = out.main.placement ?? parsed.placement
                    }
                } else if keepMarkup {
                    if let raw = SubtitleRectText.rawASSLine(for: rect) { out.main.lines.append(raw) }
                    if alsoPlainText { appendPlain(of: rect, into: &out.plain) }
                } else {
                    appendPlain(of: rect, into: &out.main)
                }
            }
        }
        // #233: WebVTT cue settings stay on the packet; ASS \an / \pos still wins when present.
        if out.main.placement == nil || (alsoPlainText && out.plain.placement == nil) {
            let vtt = WebVTTCueSettings.placement(onPacket: packet)
            out.main.placement = out.main.placement ?? vtt
            if alsoPlainText { out.plain.placement = out.plain.placement ?? vtt }
        }
        return out
    }
}

/// Packet-by-packet decoder for embedded subtitle streams (SubRip/ASS/SSA/WebVTT/mov_text/PGS/DVB/DVD/Teletext).
final class EmbeddedSubtitleDecoder {
    struct SubtitleEvent: @unchecked Sendable {
        let cues: [SubtitleCue], isPGS: Bool, pgsTrimAt: Double?
        var textTrimAt: Double? = nil, isSelfContainedPGS: Bool = false
    }
    enum PGSCompositionState: Sendable, Equatable {
        case normal, acquisitionPoint, epochStart
        var isSelfContained: Bool { self != .normal }
    }
    private struct RunKey: Hashable {
        let text: String, color: UInt32, styleBits: UInt8, fontName: String?, fontSize: Int?
    }
    private enum BodyKey: Hashable {
        case text(String), richText([RunKey]), image(Int, Int, CGFloat, CGFloat, CGFloat, CGFloat)
    }
    private struct EventKey: Hashable {
        let startTime: Double, endTime: Double, bodies: [BodyKey], alignment: Int?, posX: CGFloat?, posY: CGFloat?
    }

    private nonisolated(unsafe) static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    let codecID: AVCodecID
    private let session: SubtitleCodecSession
    private var nextCueID = 0, seenKeys: Set<EventKey> = [], pendingPGSCompositionState: PGSCompositionState?
    private let sourceVideoWidth: Int32, sourceVideoHeight: Int32, pqPalette: Bool

    convenience init?(stream: UnsafeMutablePointer<AVStream>, sourceVideoWidth: Int32, sourceVideoHeight: Int32,
                      sourceIsPQ: Bool = false, preserveASSMarkup: Bool = false, teletextPage: Int? = nil) {
        guard let codecpar = stream.pointee.codecpar else { return nil }
        self.init(codecpar: codecpar, sourceVideoWidth: sourceVideoWidth, sourceVideoHeight: sourceVideoHeight,
                  sourceIsPQ: sourceIsPQ, preserveASSMarkup: preserveASSMarkup, teletextPage: teletextPage,
                  textLanguage: SubtitleTextCharset.declaredLanguage(of: stream))
        stream.pointee.discard = AVDISCARD_NONE
    }

    init?(codecpar: UnsafePointer<AVCodecParameters>, sourceVideoWidth: Int32, sourceVideoHeight: Int32,
          sourceIsPQ: Bool = false, preserveASSMarkup: Bool = false, teletextPage: Int? = nil, textLanguage: String? = nil) {
        guard codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else { return nil }
        let id = codecpar.pointee.codec_id
        guard let session = try? SubtitleCodecSession(
            codecpar: codecpar, preserveASSMarkup: preserveASSMarkup, splitHeaderEvents: false,
            language: textLanguage, options: Self.decoderOptions(for: id, teletextPage: teletextPage),
            configure: { ctx in
                // AE#971: never seed DVB canvas; dvbsubdec reads DDS or 720x576 only when unset.
                if Self.isBitmapCodec(id), id != AV_CODEC_ID_DVB_SUBTITLE {
                    if ctx.pointee.width == 0 { ctx.pointee.width = sourceVideoWidth }
                    if ctx.pointee.height == 0 { ctx.pointee.height = sourceVideoHeight }
                }
            }
        ) else { return nil }
        self.codecID = id; self.session = session
        self.sourceVideoWidth = sourceVideoWidth; self.sourceVideoHeight = sourceVideoHeight
        self.pqPalette = sourceIsPQ && id == AV_CODEC_ID_HDMV_PGS_SUBTITLE
    }

    /// Decode `packet` on absolute source PTS seconds (never subtract stream.start_time).
    func decode(packet: UnsafeMutablePointer<AVPacket>, streamTimeBase: AVRational) -> SubtitleEvent? {
        let ctx = session.codecCtx
        var sub = AVSubtitle(), gotSub: Int32 = 0, fixedPayload: [UInt8]? = nil
        let ret = decodeWithFixups(pkt: packet, sub: &sub, gotSub: &gotSub, capturedPayload: &fixedPayload)
        let isPGS = codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE
        if isPGS, let state = Self.withDecodedPayload(for: packet, fixedPayload: fixedPayload, Self.pgsCompositionState) {
            pendingPGSCompositionState = state
        }
        // #112: synthesize trailing PGS END only when a complete ODS arrived without END.
        if gotSub == 0, isPGS, packet.pointee.size > 30,
           Self.withDecodedPayload(for: packet, fixedPayload: fixedPayload, Self.pgsPayloadWarrantsSyntheticEnd) {
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 3 + Int(AV_INPUT_BUFFER_PADDING_SIZE)) { buf in
                buf.initialize(repeating: 0); buf[0] = 0x80
                var endPkt = AVPacket()
                endPkt.data = buf.baseAddress; endPkt.size = 3; endPkt.pts = packet.pointee.pts
                endPkt.dts = packet.pointee.dts; endPkt.duration = packet.pointee.duration
                endPkt.stream_index = packet.pointee.stream_index
                _ = avcodec_decode_subtitle2(ctx, &sub, &gotSub, &endPkt)
            }
        }
        guard ret >= 0, gotSub != 0 else { if gotSub != 0 { avsubtitle_free(&sub) }; return nil }
        let isTeletext = codecID == AV_CODEC_ID_DVB_TELETEXT
        let (_, startTime, endTime) = session.timing(
            packet: packet, sub: sub, tbSec: Double(streamTimeBase.num) / Double(streamTimeBase.den), path: "embedded")
        let canvasW = ctx.pointee.width > 0 ? ctx.pointee.width : sourceVideoWidth
        let canvasH = ctx.pointee.height > 0 ? ctx.pointee.height : sourceVideoHeight
        let reportedCanvas: CGSize? = switch codecID {
        case AV_CODEC_ID_DVB_SUBTITLE:
            sourceVideoWidth > 0 && sourceVideoHeight > 0 ? CGSize(width: Int(sourceVideoWidth), height: Int(sourceVideoHeight)) : nil
        case AV_CODEC_ID_DVD_SUBTITLE:
            Self.dvdReportedCanvas(canvas: CGSize(width: Int(canvasW), height: Int(canvasH)),
                                   video: CGSize(width: Int(sourceVideoWidth), height: Int(sourceVideoHeight)))
        default: nil
        }
        let extracted = session.extractRects(from: sub, packet: packet, videoWidth: Int(canvasW), videoHeight: Int(canvasH),
                                             reportedCanvas: reportedCanvas, pqPalette: pqPalette)
        avsubtitle_free(&sub)
        var bodies = extracted.main.styledBodies + extracted.images.map(SubtitleCue.Body.image)
        if let merged = extracted.main.mergedText { bodies.append(.text(merged)) }
        let isClear = bodies.isEmpty
        guard (endTime > startTime || (isClear && isTeletext)), (!isClear || isPGS || isTeletext) else { return nil }
        if seenKeys.count > 4096 { seenKeys.removeAll(keepingCapacity: true) }
        if !isClear, !seenKeys.insert(Self.makeEventKey(
            startTime: startTime, endTime: endTime, bodies: bodies, placement: extracted.main.placement)).inserted { return nil }
        let cueIDStart = nextCueID; nextCueID += bodies.count
        let cues = bodies.enumerated().map { offset, body -> SubtitleCue in
            var cuePlacement = extracted.main.placement; if case .image = body { cuePlacement = nil }
            return SubtitleCue(id: cueIDStart + offset, startTime: startTime, endTime: endTime, body: body, placement: cuePlacement)
        }
        let selfContained = isPGS && (pendingPGSCompositionState?.isSelfContained ?? false)
        pendingPGSCompositionState = nil
        return SubtitleEvent(cues: cues, isPGS: isPGS, pgsTrimAt: isPGS ? startTime : nil,
                             textTrimAt: isTeletext ? startTime : nil, isSelfContainedPGS: selfContained)
    }

    private static func makeEventKey(
        startTime: Double, endTime: Double, bodies: [SubtitleCue.Body], placement: SubtitleTextPlacement?
    ) -> EventKey {
        let bodyKeys = bodies.map { body -> BodyKey in
            switch body {
            case .text(let t): return .text(t)
            case .richText(let runs):
                return .richText(runs.map { r in
                    let c = r.color.map { (1 << 24) | (UInt32($0.r) << 16) | (UInt32($0.g) << 8) | UInt32($0.b) } ?? 0
                    let s: UInt8 = (r.isBold ? 1 : 0) | (r.isItalic ? 2 : 0) | (r.isUnderlined ? 4 : 0) | (r.isStruckThrough ? 8 : 0)
                    return RunKey(text: r.text, color: c, styleBits: s, fontName: r.fontName, fontSize: r.fontSize)
                })
            case .image(let i):
                return .image(i.cgImage.width, i.cgImage.height, i.position.origin.x, i.position.origin.y,
                              i.position.size.width, i.position.size.height)
            }
        }
        return EventKey(startTime: startTime, endTime: endTime, bodies: bodyKeys,
                        alignment: placement?.alignment, posX: placement?.position?.x, posY: placement?.position?.y)
    }

    static func isBitmapCodec(_ id: AVCodecID) -> Bool {
        id == AV_CODEC_ID_HDMV_PGS_SUBTITLE || id == AV_CODEC_ID_DVB_SUBTITLE
            || id == AV_CODEC_ID_DVD_SUBTITLE || id == AV_CODEC_ID_XSUB
    }
    static func drainCatchesUp(_ id: AVCodecID) -> Bool { !isBitmapCodec(id) && id != AV_CODEC_ID_DVB_TELETEXT }
    static func decoderOptions(for id: AVCodecID, teletextPage: Int?) -> [String: String] {
        id == AV_CODEC_ID_DVB_TELETEXT ? ["txt_format": "ass", "txt_page": teletextPage.map(String.init) ?? "subtitle"] : [:]
    }

    private static func forEachPGSSegment(_ base: UnsafePointer<UInt8>?, count: Int, _ visit: (UInt8, Int, Int) -> Bool) {
        guard let base, count >= 3 else { return }
        var i = 0
        while i + 3 <= count {
            let len = (Int(base[i + 1]) << 8) | Int(base[i + 2]), bodyStart = i + 3
            if !visit(base[i], bodyStart, len) { return }
            let next = bodyStart + len; if next <= i { break }; i = next
        }
    }

    private static func withDecodedPayload<R>(
        for packet: UnsafeMutablePointer<AVPacket>, fixedPayload: [UInt8]?, _ body: (UnsafePointer<UInt8>?, Int) -> R
    ) -> R {
        fixedPayload.map { $0.withUnsafeBufferPointer { body($0.baseAddress, $0.count) } }
            ?? body(packet.pointee.data, Int(packet.pointee.size))
    }

    static func pgsPayloadWarrantsSyntheticEnd(_ base: UnsafePointer<UInt8>?, count: Int) -> Bool {
        guard let base else { return false }
        var sawComplete = false, sawEnd = false
        forEachPGSSegment(base, count: count) { type, bodyStart, len in
            if type == 0x80 { sawEnd = true; return false }
            if type == 0x15, len >= 4, bodyStart + 3 < count, (base[bodyStart + 3] & 0x40) != 0 { sawComplete = true }
            return true
        }
        return !sawEnd && sawComplete
    }

    static func pgsCompositionState(_ base: UnsafePointer<UInt8>?, count: Int) -> PGSCompositionState? {
        guard let base else { return nil }
        var result: PGSCompositionState?
        forEachPGSSegment(base, count: count) { type, bodyStart, len in
            guard type == 0x16 else { return true }
            let off = bodyStart + 7; guard len >= 8, off < count else { return false }
            let bits = base[off] & 0xC0
            result = bits == 0x40 ? .acquisitionPoint : (bits == 0x80 ? .epochStart : .normal)
            return false
        }
        return result
    }

    // MARK: - Decode fixups (zlib/gzip Matroska wrappers, PGS PES strip, charset re-encode)

    private func decodeWithFixups(pkt: UnsafeMutablePointer<AVPacket>, sub: UnsafeMutablePointer<AVSubtitle>,
                                  gotSub: UnsafeMutablePointer<Int32>, capturedPayload: inout [UInt8]?) -> Int32 {
        guard let data = pkt.pointee.data, pkt.pointee.size > 2 else {
            return session.decodeTextPacket(pkt, sub: sub, gotSub: gotSub)
        }
        let size = Int(pkt.pointee.size)
        if let inflated = Self.inflateWrappedPayload(data, size: size) {
            let payload = SubtitleTextCharset.isPlainText(codecID) ? (session.textReader.utf8Payload(inflated) ?? inflated) : inflated
            capturedPayload = payload
            return SubtitleTextCharset.decode(payload, as: pkt, ctx: session.codecCtx, sub: sub, gotSub: gotSub)
        }
        if codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE, size > 10, data[0] == 0x50, data[1] == 0x47 {
            let stripped = Array(UnsafeBufferPointer(start: data + 10, count: size - 10))
            capturedPayload = stripped
            return SubtitleTextCharset.decode(stripped, as: pkt, ctx: session.codecCtx, sub: sub, gotSub: gotSub)
        }
        return session.decodeTextPacket(pkt, sub: sub, gotSub: gotSub)
    }

    private static func inflateWrappedPayload(_ src: UnsafePointer<UInt8>, size: Int) -> [UInt8]? {
        if src[0] == 0x78, src[1] == 0x01 || src[1] == 0x5E || src[1] == 0x9C || src[1] == 0xDA, size > 6 {
            return inflateDeflateStream(src + 2, size: size - 6, originalSize: size)
        }
        guard size > 18, src[0] == 0x1F, src[1] == 0x8B else { return nil }
        let flg = src[3]; var off = 10
        if flg & 0x04 != 0 {
            guard off + 2 <= size else { return nil }
            off += 2 + (Int(src[off]) | (Int(src[off + 1]) << 8)); guard off <= size else { return nil }
        }
        for flag in [UInt8(0x08), 0x10] where flg & flag != 0 {
            while off < size && src[off] != 0 { off += 1 }; off += 1; guard off <= size else { return nil }
        }
        if flg & 0x02 != 0 { off += 2; guard off <= size else { return nil } }
        return off < size - 8 ? inflateDeflateStream(src + off, size: size - off - 8, originalSize: size) : nil
    }

    private static func inflateDeflateStream(_ src: UnsafePointer<UInt8>, size: Int, originalSize: Int) -> [UInt8]? {
        guard size > 0 else { return nil }
        var cap = max(originalSize * 8, 4096)
        while cap <= 8 * 1024 * 1024 {
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: cap); defer { dst.deallocate() }
            let written = compression_decode_buffer(dst, cap, src, size, nil, COMPRESSION_ZLIB)
            if written > 0 && written < cap { return Array(UnsafeBufferPointer(start: dst, count: written)) }
            if written == 0 { return nil }
            cap *= 2
        }
        return nil
    }

    /// AE#993: map a rescaled DVD plane onto the video frame (or 16:9 frame when cropped wider than 16:9).
    static func dvdReportedCanvas(canvas: CGSize, video: CGSize) -> CGSize? {
        guard canvas.width > 0, canvas.height > 0, video.width > 0, video.height > 0, canvas.width != video.width else { return nil }
        let widescreen: CGFloat = 16.0 / 9.0
        return video.width / video.height > widescreen * 1.02
            ? CGSize(width: video.width, height: (video.width / widescreen).rounded()) : video
    }

    // MARK: - Bitmap rect -> CGImage (stack LUTs, UInt64 transparent-index crop, uninitialized blit)

    static func imageForSubtitleRect(
        _ rect: UnsafeMutablePointer<AVSubtitleRect>, videoWidth: Int, videoHeight: Int,
        reportedCanvas: CGSize? = nil, pqPalette: Bool = false
    ) -> SubtitleImage? {
        let r = rect.pointee
        guard r.type == SUBTITLE_BITMAP, r.w > 0, r.h > 0,
              let pixelsPtr = r.data.0, let palettePtr = r.data.1 else { return nil }
        let width = Int(r.w), height = Int(r.h), stride = Int(r.linesize.0)
        guard stride >= width, width * height <= Int(FFmpegDecoderContext.maxSubtitlePixels) else { return nil }

        return withUnsafeTemporaryAllocation(of: Bool.self, capacity: 256) { visible -> SubtitleImage? in
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 256) { lut -> SubtitleImage? in
                visible.initialize(repeating: false); lut.initialize(repeating: 0)
                func buildLUT(usePQ: Bool) -> Int {
                    var whites = 0
                    for i in 0..<256 {
                        var b = UInt32(palettePtr[i * 4]), g = UInt32(palettePtr[i * 4 + 1]), red = UInt32(palettePtr[i * 4 + 2])
                        let a = UInt32(palettePtr[i * 4 + 3])
                        if usePQ, a > 0 {
                            let rgb = PQSubtitlePalette.sRGB(fromPQ: UInt8(red), UInt8(g), UInt8(b))
                            (red, g, b) = (UInt32(rgb.r), UInt32(rgb.g), UInt32(rgb.b))
                        }
                        visible[i] = palettePtr[i * 4 + 3] >= 8
                        let packed = ((red * a + 127) / 255) | (((g * a + 127) / 255) << 8)
                            | (((b * a + 127) / 255) << 16) | (a << 24)
                        lut[i] = packed; if packed == .max { whites += 1 }
                    }
                    return whites
                }
                let opaqueWhites = buildLUT(usePQ: pqPalette)
                var minX = width, minY = height, maxX = -1, maxY = -1
                for y in 0..<height {
                    let row = pixelsPtr + y * stride
                    var x = 0, first = -1
                    while x < width {
                        let b = row[x]; if visible[Int(b)] { first = x; break }
                        let bg = UInt64(b) &* 0x0101_0101_0101_0101, start = x
                        while x + 8 <= width, UnsafeRawPointer(row + x).loadUnaligned(as: UInt64.self) == bg { x += 8 }
                        if x == start { x += 1 }
                    }
                    guard first >= 0 else { continue }
                    if minY == height { minY = y }; maxY = y; if first < minX { minX = first }
                    let stop = max(first, maxX + 1); var rx = width - 1
                    while rx >= stop {
                        let b = row[rx]; if visible[Int(b)] { maxX = rx; break }
                        let bg = UInt64(b) &* 0x0101_0101_0101_0101, start = rx
                        while rx >= stop + 7, UnsafeRawPointer(row + rx - 7).loadUnaligned(as: UInt64.self) == bg { rx -= 8 }
                        if rx == start { rx -= 1 }
                    }
                    if maxX < first { maxX = first }
                }
                guard maxX >= minX, maxY >= minY else { return nil }
                let cropW = maxX - minX + 1, cropH = maxY - minY + 1, byteCount = cropW * cropH * 4
                // AE#1006: SDR PGS muxed with HDR video clips contrast under PQ; rebuild LUT as SDR without re-cropping.
                if pqPalette, opaqueWhites > 1,
                   PQSubtitlePalette.losesContrast(pixels: pixelsPtr + minY * stride + minX, stride: stride,
                                                   width: cropW, height: cropH, palette: palettePtr, converted: Array(lut)) {
                    _ = buildLUT(usePQ: false)
                }
                guard let rawBuf = malloc(byteCount) else { return nil }
                let out = rawBuf.bindMemory(to: UInt32.self, capacity: cropW * cropH)
                for cy in 0..<cropH {
                    let src = pixelsPtr + (minY + cy) * stride + minX, dst = out + cy * cropW
                    for cx in 0..<cropW { dst[cx] = lut[Int(src[cx])].littleEndian }
                }
                let data = Data(bytesNoCopy: rawBuf, count: byteCount, deallocator: .free)
                guard let provider = CGDataProvider(data: data as CFData), let colorSpace = sRGBColorSpace,
                      let cgImage = CGImage(width: cropW, height: cropH, bitsPerComponent: 8, bitsPerPixel: 32,
                                            bytesPerRow: cropW * 4, space: colorSpace,
                                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                else { return nil }
                let position = videoWidth > 0 && videoHeight > 0
                    ? CGRect(x: Double(Int(r.x) + minX) / Double(videoWidth), y: Double(Int(r.y) + minY) / Double(videoHeight),
                             width: Double(cropW) / Double(videoWidth), height: Double(cropH) / Double(videoHeight))
                    : CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.15)
                return SubtitleImage(cgImage: cgImage, position: position,
                                     canvasSize: reportedCanvas ?? CGSize(width: videoWidth, height: videoHeight),
                                     isForced: (r.flags & AV_SUBTITLE_FLAG_FORCED) != 0)
            }
        }
    }
}
