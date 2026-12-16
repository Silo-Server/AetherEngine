import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

enum SubtitleDecoderError: Error, CustomStringConvertible, LocalizedError {
    case openFailed(code: Int32), noSubtitleStream, streamIndexNotSubtitle(index: Int32)
    case noDecoder, textLimitExceeded, unsupportedTextCodec, codecOpenFailed(code: Int32)
    case truncated(partial: [SidecarDecodeResult], code: Int32), httpStatus(Int)

    var description: String {
        switch self {
        case .openFailed(let c): "SubtitleDecoder: open failed (\(FFmpegErr.text(for: c)))"
        case .noSubtitleStream: "SubtitleDecoder: file has no subtitle stream"
        case .streamIndexNotSubtitle(let i): "SubtitleDecoder: stream \(i) is out of range or not a subtitle stream"
        case .noDecoder: "SubtitleDecoder: no decoder for the subtitle codec"
        case .textLimitExceeded: "SubtitleDecoder: text resource limit"
        case .unsupportedTextCodec: "SubtitleDecoder: unsupported text codec"
        case .codecOpenFailed(let c): "SubtitleDecoder: decoder open failed (\(FFmpegErr.text(for: c)))"
        case .truncated(let p, let c):
            "SubtitleDecoder: source ended early (\(FFmpegErr.text(for: c))) after \(p.map { String($0.cues.count) }.joined(separator: "/")) cues"
        case .httpStatus(let s): "SubtitleDecoder: the sidecar was answered with HTTP \(s)"
        }
    }
    var errorDescription: String? { description }
}

/// Result of a sidecar decode: cues, optional ASS header, optional plain cues (#600), or bitmap packets (#921).
struct SidecarDecodeResult {
    let cues: [SubtitleCue], assHeader: String?
    var plainCues: [SubtitleCue]? = nil, bitmapSource: SidecarBitmapSource? = nil
}

/// AE#984: whole-body GET for HTTP text sidecars (SRT, WebVTT, ASS/SSA) into a temporary file.
enum SidecarTextFetch {
    static let maximumBodyBytes = 64 * 1024 * 1024
    static let requestTimeout: TimeInterval = 120, resourceTimeout: TimeInterval = 300
    static let textExtensions: Set<String> = ["srt", "subrip", "vtt", "webvtt", "ass", "ssa"]

    static func appliesTo(_ url: URL, formatHint: String?) -> Bool {
        guard let s = url.scheme?.lowercased(), s == "http" || s == "https" else { return false }
        return textExtensions.contains((formatHint ?? url.pathExtension).lowercased())
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = requestTimeout; cfg.timeoutIntervalForResource = resourceTimeout
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return EngineNetwork.configure(cfg)
    }

    static let session = EngineNetwork.SharedSession {
        URLSession(configuration: sessionConfiguration(), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }

    static func download(_ url: URL, headers: [String: String], formatHint: String?, session: URLSession? = nil) async throws -> URL {
        let (session, lease) = Self.session.session(or: session)
        defer { withExtendedLifetime(lease) {} }
        var request = URLRequest(engineURL: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await BoundedFetch.data(for: request, session: session, limit: maximumBodyBytes) }
        catch is BoundedFetch.Exceeded { throw SubtitleDecoderError.textLimitExceeded }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { throw SubtitleDecoderError.httpStatus(status) }
        try Task.checkCancellation()
        let ext = (formatHint ?? url.pathExtension).lowercased()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("aether-sidecar-\(UUID().uuidString)")
            .appendingPathExtension(textExtensions.contains(ext) ? ext : "txt")
        try data.write(to: file, options: .atomic); return file
    }
}

/// One-shot decoder for sidecar subtitle files (.srt/.ass/.vtt/.ssa/.sup/.mks).
enum SubtitleDecoder {
    #if DEBUG
    private struct ValidationObserver: Sendable {
        var handler: (@Sendable (URL) -> Void)?
    }
    private static let validationObserver = OSAllocatedUnfairLock(initialState: ValidationObserver())
    static var preparedFileValidationObserverForTesting: (@Sendable (URL) -> Void)? {
        get { validationObserver.withLock { $0.handler } }
        set { validationObserver.withLock { $0.handler = newValue } }
    }
    #endif

    static let sidecarIdleTimeout: TimeInterval = 60

    private struct DecodeRequest: Sendable {
        var url: URL, httpHeaders: [String: String], httpRequestAuthorization: HTTPRequestAuthorization? = nil
        var preserveASSMarkup: Bool, alsoPlainText = false, requested: [Int32?]? = nil
        var idleTimeout: TimeInterval = sidecarIdleTimeout, preparationPolicy: ExternalSubtitlePreparationPolicy? = nil
        var sequentialSource = false, keepsBitmapPackets = false, formatHint: String? = nil, languages: [String?] = []
    }

    static func decodeFile(
        url: URL, httpHeaders: [String: String] = [:],
        httpRequestAuthorization: HTTPRequestAuthorization? = nil, preserveASSMarkup: Bool = false,
        sourceStreamIndex: Int32? = nil, idleTimeout: TimeInterval = sidecarIdleTimeout,
        preparationPolicy: ExternalSubtitlePreparationPolicy? = nil, sequentialSource: Bool = false,
        keepsBitmapPackets: Bool = false, formatHint: String? = nil, language: String? = nil
    ) async throws -> SidecarDecodeResult {
        let req = DecodeRequest(url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization,
                                preserveASSMarkup: preserveASSMarkup, requested: sourceStreamIndex.map { [$0] },
                                idleTimeout: idleTimeout, preparationPolicy: preparationPolicy, sequentialSource: sequentialSource,
                                keepsBitmapPackets: keepsBitmapPackets, formatHint: formatHint, languages: [language])
        guard let only = try await decode(req).first else { throw SubtitleDecoderError.noSubtitleStream }
        return only
    }

    static func decodeFile(
        url: URL, httpHeaders: [String: String] = [:],
        httpRequestAuthorization: HTTPRequestAuthorization? = nil, preserveASSMarkup: Bool = false,
        alsoPlainText: Bool = false, sourceStreamIndices: [Int32?],
        sequentialSource: Bool = false, formatHint: String? = nil, languages: [String?] = []
    ) async throws -> [SidecarDecodeResult] {
        guard !sourceStreamIndices.isEmpty else { return [] }
        return try await decode(DecodeRequest(url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization,
                                              preserveASSMarkup: preserveASSMarkup, alsoPlainText: alsoPlainText,
                                              requested: sourceStreamIndices, sequentialSource: sequentialSource,
                                              formatHint: formatHint, languages: languages))
    }

    private static func decode(_ req: DecodeRequest) async throws -> [SidecarDecodeResult] {
        if !req.sequentialSource, req.preparationPolicy == nil, req.httpRequestAuthorization == nil,
           req.idleTimeout == sidecarIdleTimeout, req.requested?.contains(where: { $0 != nil }) != true,
           SidecarTextFetch.appliesTo(req.url, formatHint: req.formatHint) {
            let local = try await SidecarTextFetch.download(req.url, headers: req.httpHeaders, formatHint: req.formatHint)
            defer { try? FileManager.default.removeItem(at: local) }
            var localReq = req; localReq.url = local; localReq.httpHeaders = [:]; localReq.formatHint = nil
            return try await decode(localReq)
        }
        let token = CancelFlag()
        return try await withTaskCancellationHandler {
            try await BlockingWork.detached(priority: .userInitiated) { try decodeBlocking(req, token: token) }.value
        } onCancel: { token.cancel() }
    }

    private static func decodeBlocking(_ req: DecodeRequest, token: CancelFlag) throws -> [SidecarDecodeResult] {
        if token.isCancelled { throw CancellationError() }
        var relay: HLSOriginRelay?, server: HLSLocalServer?
        defer { relay?.stop(); server?.stop() }
        var effective = req
        if let auth = req.httpRequestAuthorization {
            let transport = HLSOriginRelay(authorization: auth, resourceTimeout: nil, idleTimeout: req.idleTimeout,
                                           rawResources: true, onRequestFailure: { [weak token] in token?.failSource() })
            relay = transport; let localServer = HLSLocalServer(relay: transport); server = localServer
            try localServer.start(); token.register(relay: transport, server: localServer)
            guard let localURL = localServer.relayURL(for: req.url) else { throw URLError(.unsupportedURL) }
            effective.url = localURL; effective.httpHeaders = [:]
        }
        let result: [SidecarDecodeResult]
        do { result = try decodeFileSync(effective, cancel: token) }
        catch where effective.sequentialSource && rangedOpenMayRecover(error) && !token.isCancelled && !token.didFailSource {
            let first = error; effective.sequentialSource = false
            do { result = try decodeFileSync(effective, cancel: token) } catch {
                if token.isCancelled { throw CancellationError() }
                guard case SubtitleDecoderError.truncated(let kept, _) = first else { throw error }
                if case SubtitleDecoderError.truncated(let again, _) = error,
                   again.reduce(0, { $0 + $1.cues.count }) > kept.reduce(0, { $0 + $1.cues.count }) { throw error }
                throw first
            }
        }
        if token.isCancelled { throw CancellationError() }
        return result
    }

    private static func rangedOpenMayRecover(_ error: Error) -> Bool {
        switch error {
        case SubtitleDecoderError.openFailed(let c): return c == FFmpegErr.eio
        case SubtitleDecoderError.truncated, AVIOReaderError.noResponse: return true
        case AVIOReaderError.httpStatus(let s): return ![401, 403, 404, 407, 410].contains(s)
        default: return false
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private struct State {
            var cancelled = false, sourceFailed = false
            var reader: AVIOReader?, relay: HLSOriginRelay?, server: HLSLocalServer?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var isCancelled: Bool { state.withLockUnchecked { $0.cancelled } }
        var didFailSource: Bool { state.withLockUnchecked { $0.sourceFailed } }
        func cancel() { stop(cancel: true) }
        func failSource() { stop(cancel: false) }
        private func stop(cancel: Bool) {
            let (r, t, s) = state.withLockUnchecked { st -> (AVIOReader?, HLSOriginRelay?, HLSLocalServer?) in
                if cancel { st.cancelled = true } else { st.sourceFailed = true }
                return (st.reader, st.relay, st.server)
            }
            t?.stop(); r?.markClosed(); s?.stop()
        }
        func register(relay: HLSOriginRelay, server: HLSLocalServer) {
            if state.withLockUnchecked({ s -> Bool in s.relay = relay; s.server = server; return s.cancelled }) { relay.stop(); server.stop() }
        }
        func register(_ r: AVIOReader) {
            if state.withLockUnchecked({ s -> Bool in s.reader = r; return s.cancelled }) { r.markClosed() }
        }
    }

    // MARK: - Per-stream decode state (backed by shared SubtitleCodecSession)

    private final class StreamDecode {
        let session: SubtitleCodecSession
        let tbSec: Double, codedWidth: Int, codedHeight: Int, preparationPolicy: ExternalSubtitlePreparationPolicy?
        var textBytes = 0, limitExceeded = false, decodeFailed = false
        var cues: [SubtitleCue] = [], nextID = 0, plainCues: [SubtitleCue]?
        var pendingImageCueIndices: [Int] = [], lastPktPTS = 0.0

        init(streamIndex: Int32, stream: UnsafeMutablePointer<AVStream>, preserveASSMarkup: Bool,
             alsoPlainText: Bool, preparationPolicy: ExternalSubtitlePreparationPolicy?, languageHint: String?) throws {
            guard let codecpar = stream.pointee.codecpar else { throw SubtitleDecoderError.streamIndexNotSubtitle(index: streamIndex) }
            if preparationPolicy != nil,
               ![AV_CODEC_ID_SUBRIP, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA].contains(codecpar.pointee.codec_id) {
                throw SubtitleDecoderError.unsupportedTextCodec
            }
            self.session = try SubtitleCodecSession(
                codecpar: codecpar, preserveASSMarkup: preserveASSMarkup, splitHeaderEvents: true,
                language: SubtitleTextCharset.declaredLanguage(of: stream) ?? languageHint)
            let tb = stream.pointee.time_base; self.tbSec = Double(tb.num) / Double(tb.den)
            self.codedWidth = Int(codecpar.pointee.width); self.codedHeight = Int(codecpar.pointee.height)
            self.preparationPolicy = preparationPolicy; self.plainCues = session.keepMarkup && alsoPlainText ? [] : nil
        }

        func decodeHeaderEvents(cancel: CancelFlag) {
            guard !session.headerEvents.isEmpty, tbSec > 0, let pkt = av_packet_alloc() else { return }
            defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
            for event in session.headerEvents {
                if limitExceeded || decodeFailed || cancel.isCancelled { return }
                guard let pts = SourceTimestampBounds.roundedTicks(event.startSeconds / tbSec),
                      av_new_packet(pkt, Int32(event.payload.count)) >= 0 else { continue }
                event.payload.withUnsafeBytes { if let b = $0.baseAddress, let d = pkt.pointee.data { memcpy(d, b, event.payload.count) } }
                pkt.pointee.pts = pts; pkt.pointee.dts = pts
                pkt.pointee.duration = max(0, SourceTimestampBounds.roundedTicks(event.durationSeconds / tbSec) ?? 0)
                decode(packet: pkt); av_packet_unref(pkt)
            }
        }

        func decode(packet pkt: UnsafeMutablePointer<AVPacket>) {
            var sub = AVSubtitle(), gotSub: Int32 = 0
            let ret = session.decodeTextPacket(pkt, sub: &sub, gotSub: &gotSub)
            if preparationPolicy != nil && ret < 0 { decodeFailed = true; return }
            guard ret >= 0, gotSub != 0 else { return }

            let (pktPTS, start, end) = session.timing(packet: pkt, sub: sub, tbSec: tbSec, path: "sidecar")
            lastPktPTS = pktPTS
            for idx in pendingImageCueIndices where cues[idx].startTime < pktPTS && cues[idx].endTime > pktPTS {
                cues[idx] = cues[idx].with(endTime: pktPTS)
            }
            pendingImageCueIndices.removeAll(keepingCapacity: true)

            let extracted = session.extractRects(from: sub, packet: pkt, alsoPlainText: plainCues != nil,
                                                 videoWidth: codedWidth, videoHeight: codedHeight)
            avsubtitle_free(&sub)
            guard end > start else { return }
            if plainCues != nil { emitText(extracted.plain, start: start, end: end, plain: true) }
            emitText(extracted.main, start: start, end: end, plain: false)
            for image in extracted.images {
                let idx = cues.count
                append(start: start, end: end, body: .image(image), placement: nil)
                if cues.count > idx { pendingImageCueIndices.append(idx) }
            }
        }

        func flush(cancel: CancelFlag) {
            var flushPkt = AVPacket()
            while !cancel.isCancelled && !limitExceeded {
                var flushSub = AVSubtitle(), gotFlush: Int32 = 0
                let ret = avcodec_decode_subtitle2(session.codecCtx, &flushSub, &gotFlush, &flushPkt)
                if preparationPolicy != nil && ret < 0 && ret != FFmpegErr.eof { decodeFailed = true; break }
                guard ret >= 0, gotFlush != 0 else { break }
                let startOff = Double(flushSub.start_display_time) / 1000.0
                let endOff = flushSub.end_display_time > 0
                    ? Double(flushSub.end_display_time) / 1000.0 : startOff + SubtitleEventEnd.openEndedFallbackSeconds
                var main = SubtitleCodecSession.TextOutput(), plain = SubtitleCodecSession.TextOutput()
                if flushSub.num_rects > 0, let rects = flushSub.rects {
                    for i in 0..<Int(flushSub.num_rects) {
                        guard let rect = rects[i] else { continue }
                        if let t = session.keepMarkup ? SubtitleRectText.rawASSLine(for: rect) : SubtitleRectText.plainText(for: rect) {
                            main.lines.append(t)
                        }
                        if plainCues != nil, let t = SubtitleRectText.plainText(for: rect) { plain.lines.append(t) }
                    }
                }
                avsubtitle_free(&flushSub)
                let start = lastPktPTS + startOff, end = lastPktPTS + endOff
                guard end > start else { continue }
                emitText(main, start: start, end: end, plain: false)
                if plainCues != nil { emitText(plain, start: start, end: end, plain: true) }
            }
        }

        private func emitText(_ out: SubtitleCodecSession.TextOutput, start: Double, end: Double, plain: Bool) {
            func push(_ body: SubtitleCue.Body) {
                if plain {
                    if let c = plainCues?.count { plainCues?.append(SubtitleCue(id: c, startTime: start, endTime: end, body: body, placement: out.placement)) }
                } else { append(start: start, end: end, body: body, placement: out.placement) }
            }
            if let text = out.mergedText { push(.text(text)) }
            for body in out.styledBodies { push(body) }
        }

        private func append(start: Double, end: Double, body: SubtitleCue.Body, placement: SubtitleTextPlacement?) {
            if let policy = preparationPolicy {
                let count: Int
                switch body {
                case .text(let v): count = v.utf8.count
                case .richText(let runs): count = runs.reduce(0) { $0 + $1.text.utf8.count }
                case .image: limitExceeded = true; return
                }
                guard !limitExceeded, cues.count < policy.maximumCueCount, count <= policy.maximumCueBytes,
                      count <= policy.maximumTextBytes - textBytes,
                      start.isFinite, end.isFinite, start >= 0, end > start else { limitExceeded = true; return }
                textBytes += count
            }
            cues.append(SubtitleCue(id: nextID, startTime: start, endTime: end, body: body, placement: placement)); nextID += 1
        }

        var result: SidecarDecodeResult {
            SidecarDecodeResult(cues: cues.sortedByStart(\.startTime), assHeader: session.assHeader,
                                plainCues: plainCues?.sortedByStart(\.startTime))
        }
    }

    // MARK: - Synchronous core

    private static func openInput(_ req: DecodeRequest, cancel: CancelFlag) throws -> (UnsafeMutablePointer<AVFormatContext>, AVIOReader?) {
        if req.url.scheme == "http" || req.url.scheme == "https" {
            let reader = AVIOReader(url: req.url, extraHeaders: req.httpHeaders,
                                    sequentialOnly: req.sequentialSource, streamIdleTimeout: req.idleTimeout)
            cancel.register(reader) // Register BEFORE open() so cancellation aborts an in-flight probe (#32).
            try reader.open()
            guard let ctx = avformat_alloc_context() else { reader.close(); throw SubtitleDecoderError.openFailed(code: -1) }
            ctx.pointee.pb = reader.context
            var ctxPtr: UnsafeMutablePointer<AVFormatContext>? = ctx
            let ret = avformat_open_input(&ctxPtr, nil, nil, nil)
            guard ret == 0, let opened = ctxPtr else { reader.close(); throw SubtitleDecoderError.openFailed(code: ret) }
            return (opened, reader)
        }
        var ctx: UnsafeMutablePointer<AVFormatContext>?, options: OpaquePointer?, inputFormat: UnsafePointer<AVInputFormat>?
        defer { av_dict_free(&options) }
        if req.preparationPolicy != nil {
            guard req.url.isFileURL,
                  let name = ["srt": "srt", "vtt": "webvtt", "ass": "ass", "ssa": "ass"][req.url.pathExtension.lowercased()],
                  let fmt = av_find_input_format(name) else { throw SubtitleDecoderError.unsupportedTextCodec }
            inputFormat = fmt; av_dict_set(&options, "protocol_whitelist", "file", 0)
        }
        let ret = avformat_open_input(&ctx, req.url.isFileURL ? req.url.path : req.url.absoluteString, inputFormat, &options)
        guard ret == 0, let opened = ctx else { throw SubtitleDecoderError.openFailed(code: ret) }
        return (opened, nil)
    }

    private static func decodeFileSync(_ req: DecodeRequest, cancel: CancelFlag) throws -> [SidecarDecodeResult] {
        let hasPolicy = req.preparationPolicy != nil
        if let policy = req.preparationPolicy {
            #if DEBUG
            preparedFileValidationObserverForTesting?(req.url)
            #endif
            try policy.validateFile(req.url)
        }
        let (fmt, avioReader) = try openInput(req, cancel: cancel)
        var formatContext: UnsafeMutablePointer<AVFormatContext>? = fmt
        defer { avformat_close_input(&formatContext); avioReader?.close() }
        let probeRet = avformat_find_stream_info(fmt, nil)
        guard probeRet >= 0 else { throw SubtitleDecoderError.openFailed(code: probeRet) }
        let firstSub = (0..<Int(fmt.pointee.nb_streams)).first {
            fmt.pointee.streams[$0]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
        }.map(Int32.init)
        let resolved: [Int32] = try (req.requested ?? [nil]).map { request in
            guard let request else {
                guard let first = firstSub else { throw SubtitleDecoderError.noSubtitleStream }
                return first
            }
            guard request >= 0, request < Int32(fmt.pointee.nb_streams),
                  fmt.pointee.streams[Int(request)]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
            else { throw SubtitleDecoderError.streamIndexNotSubtitle(index: request) }
            return request
        }
        var decodersByStream: [Int32: StreamDecode] = [:], bitmapSources: [Int32: SidecarBitmapSource] = [:]
        defer { decodersByStream.removeAll() } // Free codec contexts before avformat_close_input.
        var languageHints: [Int32: String] = [:]
        for (pos, idx) in resolved.enumerated() where pos < req.languages.count && languageHints[idx] == nil {
            if let lang = req.languages[pos] { languageHints[idx] = lang }
        }
        for index in resolved where decodersByStream[index] == nil && bitmapSources[index] == nil {
            guard let stream = fmt.pointee.streams[Int(index)] else { throw SubtitleDecoderError.streamIndexNotSubtitle(index: index) }
            if req.keepsBitmapPackets, !hasPolicy, let source = SidecarBitmapSource(stream: stream) { bitmapSources[index] = source; continue }
            decodersByStream[index] = try StreamDecode(
                streamIndex: index, stream: stream, preserveASSMarkup: req.preserveASSMarkup,
                alsoPlainText: req.alsoPlainText, preparationPolicy: req.preparationPolicy, languageHint: languageHints[index])
        }
        var reachedEOF = false, pktPtr: UnsafeMutablePointer<AVPacket>? = trackedPacketAlloc()
        defer { trackedPacketFree(&pktPtr) }
        while let pkt = pktPtr, !cancel.isCancelled {
            let readRet = av_read_frame(fmt, pkt)
            if readRet < 0 {
                if hasPolicy && readRet != FFmpegErr.eof { throw SubtitleDecoderError.openFailed(code: readRet) }
                reachedEOF = readRet == FFmpegErr.eof; break
            }
            let decoder = decodersByStream[pkt.pointee.stream_index], bitmap = bitmapSources[pkt.pointee.stream_index]
            if decoder != nil || bitmap != nil, let stream = fmt.pointee.streams[Int(pkt.pointee.stream_index)] {
                SourceTimestampBounds.sanitize(pkt, timeBase: stream.pointee.time_base)
                decoder?.decode(packet: pkt); bitmap?.harvest(packet: pkt, timeBase: stream.pointee.time_base)
            }
            av_packet_unref(pkt)
            if hasPolicy && decodersByStream.values.contains(where: { $0.decodeFailed }) { throw SubtitleDecoderError.openFailed(code: -1) }
            if decodersByStream.values.contains(where: { $0.limitExceeded }) { throw SubtitleDecoderError.textLimitExceeded }
        }
        for decoder in decodersByStream.values {
            decoder.decodeHeaderEvents(cancel: cancel); decoder.flush(cancel: cancel)
            if decoder.limitExceeded { throw SubtitleDecoderError.textLimitExceeded }
            if hasPolicy && decoder.decodeFailed { throw SubtitleDecoderError.openFailed(code: -1) }
        }
        if hasPolicy && cancel.isCancelled { throw CancellationError() }
        if reachedEOF { bitmapSources.values.forEach { $0.finishReading() } }
        let results = resolved.compactMap { idx in
            decodersByStream[idx]?.result ?? bitmapSources[idx].map { SidecarDecodeResult(cues: [], assHeader: nil, bitmapSource: $0) }
        }
        if cancel.isCancelled { return results }
        if let ioError = fmt.pointee.pb?.pointee.error, ioError < 0 { throw SubtitleDecoderError.truncated(partial: results, code: ioError) }
        if cancel.didFailSource { throw SubtitleDecoderError.truncated(partial: results, code: FFmpegErr.eio) }
        return results
    }
}
