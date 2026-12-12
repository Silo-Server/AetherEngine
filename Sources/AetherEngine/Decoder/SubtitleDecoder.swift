import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

enum SubtitleDecoderError: Error, CustomStringConvertible, LocalizedError {
    case openFailed(code: Int32)
    case noSubtitleStream
    /// #266: a requested absolute stream index is out of range or not a subtitle stream. Reported
    /// rather than falling back to the first subtitle stream, since a silent fallback is
    /// indistinguishable from the pre-#266 behaviour the index exists to escape.
    case streamIndexNotSubtitle(index: Int32)
    case noDecoder
    case textLimitExceeded
    case unsupportedTextCodec
    case codecOpenFailed(code: Int32)
    /// The source ended in a read error, not at its end: a download cut short, a stalled origin, a
    /// later request the origin refused. `partial` holds the cues decoded before it, positional like
    /// the multi-stream result, so a caller can show them while it fetches again. A read that ends
    /// early is never reported as a complete file.
    case truncated(partial: [SidecarDecodeResult], code: Int32)
    /// AE#984: the whole-body fetch of a text sidecar was answered with this status.
    case httpStatus(Int)

    var description: String {
        switch self {
        case .openFailed(let code): "SubtitleDecoder: open failed (\(FFmpegErr.text(for: code)))"
        case .noSubtitleStream: "SubtitleDecoder: file has no subtitle stream"
        case .streamIndexNotSubtitle(let index): "SubtitleDecoder: stream \(index) is out of range or not a subtitle stream"
        case .noDecoder: "SubtitleDecoder: no decoder for the subtitle codec"
        case .textLimitExceeded: "SubtitleDecoder: text resource limit"
        case .unsupportedTextCodec: "SubtitleDecoder: unsupported text codec"
        case .codecOpenFailed(let code): "SubtitleDecoder: decoder open failed (\(FFmpegErr.text(for: code)))"
        case .truncated(let partial, let code):
            "SubtitleDecoder: source ended early (\(FFmpegErr.text(for: code))) after "
                + "\(partial.map { String($0.cues.count) }.joined(separator: "/")) cues"
        case .httpStatus(let status): "SubtitleDecoder: the sidecar was answered with HTTP \(status)"
        }
    }

    var errorDescription: String? { description }
}

/// Result of a sidecar decode: cue list plus, when preserveASSMarkup is set on an ASS/SSA file,
/// the script header ([Script Info] + [V4+ Styles] + [Events] Format line) from the stream's extradata.
/// `plainCues` (#600) is the same stream as a decode without preserveASSMarkup reads it, present only
/// when the caller asked for both readings and this stream kept its raw markup.
struct SidecarDecodeResult {
    let cues: [SubtitleCue]
    let assHeader: String?
    var plainCues: [SubtitleCue]? = nil
    /// #921: set instead of `cues` when the caller asked for a bitmap stream's packets.
    var bitmapSource: SidecarBitmapSource? = nil
}

/// One-shot decoder for sidecar subtitle files (.srt/.ass/.vtt/.ssa).
/// Opens the URL as its own AVFormatContext; sidecars are separate files the main demuxer never sees.
enum SubtitleDecoder {
    #if DEBUG
    private final class ValidationProbe: @unchecked Sendable {
        let lock = NSLock()
        var observer: (@Sendable (URL) -> Void)?
    }
    private static let validationProbe = ValidationProbe()
    static var preparedFileValidationObserverForTesting: (@Sendable (URL) -> Void)? {
        get { validationProbe.lock.withLock { validationProbe.observer } }
        set { validationProbe.lock.withLock { validationProbe.observer = newValue } }
    }
    #endif


    /// How long a sidecar fetch may go without a byte, on the relay and in the reader. A server that
    /// extracts an embedded track while it serves it delivers the body as its demux reaches each cue,
    /// so the whole transfer can take minutes and a sparse track can be quiet for a long stretch.
    /// The transfer itself has no lifetime cap.
    static let sidecarIdleTimeout: TimeInterval = 60

    /// Decode every cue from the subtitle file at `url`, cancellable via Task.cancel().
    /// When preserveASSMarkup is true, ASS/SSA cues carry the raw libavcodec event line
    /// (ReadOrder,Layer,Style,...,Text) so ASSScriptBuilder can restyle them; no effect on SRT/VTT.
    /// `sourceStreamIndex` (#266) is an ABSOLUTE AVStream index inside the container at `url`, for
    /// URLs that are containers holding several subtitle streams; nil decodes the container's first
    /// subtitle stream (the pre-#266 behaviour). An index that is out of range or names a
    /// non-subtitle stream throws `streamIndexNotSubtitle`.
    ///
    /// `sequentialSource` reads an HTTP sidecar with one unranged GET from byte 0
    /// (`AVIOReader.sequentialOnly`). For a text file, which FFmpeg reads front to back: the ranged
    /// open otherwise sends a tail prefetch, a ranged request and a range check first, and an origin
    /// that ignores Range and sends no length (a compressed subtitle response) answers each with
    /// the whole body. A container that may need a seek keeps the ranged open.
    ///
    /// `keepsBitmapPackets` (#921): a bitmap stream is read into a `SidecarBitmapSource` and not
    /// decoded at all; the result carries no cues. Text streams decode as before either way.
    static func decodeFile(
        url: URL,
        httpHeaders: [String: String] = [:],
        httpRequestAuthorization: HTTPRequestAuthorization? = nil,
        preserveASSMarkup: Bool = false,
        sourceStreamIndex: Int32? = nil,
        idleTimeout: TimeInterval = sidecarIdleTimeout,
        preparationPolicy: ExternalSubtitlePreparationPolicy? = nil,
        sequentialSource: Bool = false,
        keepsBitmapPackets: Bool = false,
        formatHint: String? = nil,
        language: String? = nil
    ) async throws -> SidecarDecodeResult {
        let results = try await decode(
            url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization,
            preserveASSMarkup: preserveASSMarkup,
            requested: sourceStreamIndex.map { [$0] }, idleTimeout: idleTimeout,
            preparationPolicy: preparationPolicy, sequentialSource: sequentialSource,
            keepsBitmapPackets: keepsBitmapPackets, formatHint: formatHint, languages: [language]
        )
        guard let only = results.first else { throw SubtitleDecoderError.noSubtitleStream }
        return only
    }

    /// #266: decode several subtitle streams from ONE pass over the container, so a host that
    /// registered one external track per embedded stream pays a single fetch instead of one per
    /// track. The result is POSITIONAL: element i holds the cues for `sourceStreamIndices[i]`, so a
    /// caller maps it straight back onto its own targets without resolving what a nil entry became.
    /// A repeated index is decoded once and returned at each of its positions. The language hints use the same order.
    ///
    /// `alsoPlainText` (#600): a stream that keeps its raw ASS markup also carries the plain-text
    /// reading of the same packets in `plainCues`, so one fetch serves both a styled overlay and a
    /// plain-text consumer (the native WebVTT rendition store).
    static func decodeFile(
        url: URL,
        httpHeaders: [String: String] = [:],
        httpRequestAuthorization: HTTPRequestAuthorization? = nil,
        preserveASSMarkup: Bool = false,
        alsoPlainText: Bool = false,
        sourceStreamIndices: [Int32?],
        sequentialSource: Bool = false,
        formatHint: String? = nil,
        languages: [String?] = []
    ) async throws -> [SidecarDecodeResult] {
        guard !sourceStreamIndices.isEmpty else { return [] }
        return try await decode(
            url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization,
            preserveASSMarkup: preserveASSMarkup, alsoPlainText: alsoPlainText,
            requested: sourceStreamIndices, idleTimeout: sidecarIdleTimeout,
            sequentialSource: sequentialSource, formatHint: formatHint, languages: languages
        )
    }

    /// `requested` nil means "the container's first subtitle stream", the pre-#266 single-stream path.
    /// `languages[i]` is the host's language for request i, used when that stream declares none.
    private static func decode(
        url: URL,
        httpHeaders: [String: String],
        httpRequestAuthorization: HTTPRequestAuthorization?,
        preserveASSMarkup: Bool,
        alsoPlainText: Bool = false,
        requested: [Int32?]?,
        idleTimeout: TimeInterval,
        preparationPolicy: ExternalSubtitlePreparationPolicy? = nil,
        sequentialSource: Bool = false,
        keepsBitmapPackets: Bool = false,
        formatHint: String? = nil, languages: [String?] = []
    ) async throws -> [SidecarDecodeResult] {
        // A registered text track streams through AVIO so a cut can be resumed and partial cues
        // recovered. A plain URL with no reader policy uses the bounded whole-body transport.
        if !sequentialSource, preparationPolicy == nil, httpRequestAuthorization == nil,
           idleTimeout == sidecarIdleTimeout, requested?.contains(where: { $0 != nil }) != true,
           SidecarTextFetch.appliesTo(url, formatHint: formatHint) {
            let local = try await SidecarTextFetch.download(url, headers: httpHeaders, formatHint: formatHint)
            defer { try? FileManager.default.removeItem(at: local) }
            return try await decode(
                url: local, httpHeaders: [:], httpRequestAuthorization: nil,
                preserveASSMarkup: preserveASSMarkup, alsoPlainText: alsoPlainText,
                requested: requested, idleTimeout: idleTimeout,
                keepsBitmapPackets: keepsBitmapPackets, languages: languages)
        }
        // Task cancellation does not reach the dispatched decode. Bridge it explicitly via
        // CancelFlag so the decode loop + AVIO reader abort promptly.
        let token = CancelFlag()
        return try await withTaskCancellationHandler {
            // The decode blocks on AVIO reads, and an authorized read waits for the host's async
            // resolver, which needs a cooperative thread. Decoding on that pool lets concurrent
            // decodes starve their own resolvers until the authorization timeout.
            try await BlockingWork.detached(priority: .userInitiated) {
                try decodeBlocking(
                    url: url, httpHeaders: httpHeaders,
                    httpRequestAuthorization: httpRequestAuthorization,
                    preserveASSMarkup: preserveASSMarkup, alsoPlainText: alsoPlainText, requested: requested,
                    idleTimeout: idleTimeout, token: token, preparationPolicy: preparationPolicy,
                    sequentialSource: sequentialSource, keepsBitmapPackets: keepsBitmapPackets,
                    languages: languages)
            }.value
        } onCancel: {
            token.cancel()
        }
    }

    private static func decodeBlocking(
        url: URL,
        httpHeaders: [String: String],
        httpRequestAuthorization: HTTPRequestAuthorization?,
        preserveASSMarkup: Bool,
        alsoPlainText: Bool,
        requested: [Int32?]?,
        idleTimeout: TimeInterval,
        token: CancelFlag,
        preparationPolicy: ExternalSubtitlePreparationPolicy?,
        sequentialSource: Bool,
        keepsBitmapPackets: Bool,
        languages: [String?]
    ) throws -> [SidecarDecodeResult] {
        if token.isCancelled { throw CancellationError() }
        // Preserve AVIO's streaming/range access to subtitle containers. Only the relay
        // sees origin credentials, including requests made by a seek or probe.
        var relay: HLSOriginRelay?
        var server: HLSLocalServer?
        defer { relay?.stop(); server?.stop() }
        var decodeURL = url
        if let httpRequestAuthorization {
            let transport = HLSOriginRelay(authorization: httpRequestAuthorization,
                resourceTimeout: nil, idleTimeout: idleTimeout,
                rawResources: true, onRequestFailure: { [weak token] in token?.failSource() })
            relay = transport
            let localServer = HLSLocalServer(relay: transport)
            server = localServer
            try localServer.start()
            token.register(relay: transport, server: localServer)
            guard let localURL = localServer.relayURL(for: url) else {
                throw URLError(.unsupportedURL)
            }
            decodeURL = localURL
        }
        func decode(sequential: Bool) throws -> [SidecarDecodeResult] {
            try decodeFileSync(
                url: decodeURL, httpHeaders: httpRequestAuthorization == nil ? httpHeaders : [:],
                preserveASSMarkup: preserveASSMarkup, alsoPlainText: alsoPlainText, requested: requested,
                idleTimeout: idleTimeout, cancel: token, preparationPolicy: preparationPolicy,
                sequentialSource: sequential, keepsBitmapPackets: keepsBitmapPackets, languages: languages
            )
        }
        let result: [SidecarDecodeResult]
        do {
            result = try decode(sequential: sequentialSource)
        } catch where sequentialSource && Self.rangedOpenMayRecover(error) && !token.isCancelled
                        && !token.didFailSource {
            // The single sequential GET has no reconnect and no retry. A text demuxer reads the whole
            // body at open, so a connection that drops mid-file fails the open or ends the read short,
            // depending on where the cut lands; a refused or unanswered request fails it outright. The
            // ranged open resumes at the frontier and retries a busy origin, which is what this read
            // had before `sequentialSource`.
            let first = error
            do {
                result = try decode(sequential: false)
            } catch {
                if token.isCancelled { throw CancellationError() }
                // A cut keeps its cues and stays retryable as a truncation; an outright failure of
                // the reopen would lose both, so the fuller cut of the two attempts is reported.
                guard case SubtitleDecoderError.truncated(let kept, _) = first else { throw error }
                if case SubtitleDecoderError.truncated(let again, _) = error,
                   again.reduce(0, { $0 + $1.cues.count }) > kept.reduce(0, { $0 + $1.cues.count }) {
                    throw error
                }
                throw first
            }
        }
        if token.isCancelled { throw CancellationError() }
        return result
    }

    /// Whether a sequential read's failure is one the ranged open can get past: the source broke off
    /// (an I/O error at open, or a read that ended short), the request went unanswered, or the origin
    /// refused it with a status other than an authentication failure or a missing resource.
    private static func rangedOpenMayRecover(_ error: Error) -> Bool {
        switch error {
        case SubtitleDecoderError.openFailed(let code): return code == FFmpegErr.eio
        case SubtitleDecoderError.truncated: return true
        case AVIOReaderError.noResponse: return true
        case AVIOReaderError.httpStatus(let status): return ![401, 403, 404, 407, 410].contains(status)
        default: return false
        }
    }

    /// Thread-safe cancellation token for the dispatched decode; also aborts any registered AVIO reader.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var sourceFailed = false
        private var reader: AVIOReader?
        private var relay: HLSOriginRelay?
        private var server: HLSLocalServer?

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
            stopSource()
        }

        /// The relay saw a request fail. Ends the source without cancelling the decode: the cues
        /// already read (a text sidecar's whole body is queued at open) are still decoded, and
        /// the decode then reports itself truncated rather than complete.
        func failSource() {
            lock.lock()
            sourceFailed = true
            lock.unlock()
            stopSource()
        }

        private func stopSource() {
            lock.lock()
            let r = reader
            let transport = relay
            let localServer = server
            lock.unlock()
            transport?.stop()
            r?.markClosed()
            localServer?.stop()
        }

        var didFailSource: Bool {
            lock.lock(); defer { lock.unlock() }; return sourceFailed
        }

        func register(relay: HLSOriginRelay, server: HLSLocalServer) {
            lock.lock()
            let wasCancelled = cancelled
            self.relay = relay
            self.server = server
            lock.unlock()
            if wasCancelled { relay.stop(); server.stop() }
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }; return cancelled
        }

        func register(_ r: AVIOReader) {
            lock.lock()
            let wasCancelled = cancelled
            reader = r
            lock.unlock()
            if wasCancelled { r.markClosed() }
        }
    }

    // MARK: - Per-stream decode state

    /// One decoder plus its accumulated cues, so #266 can run several streams off a single read
    /// loop. Every field here used to be a local in `decodeFileSync`; the timing anchor, the ASS
    /// PlayRes and the open-image bookkeeping are all per-stream and must not be shared.
    private final class StreamDecode {
        let streamIndex: Int32
        let codecCtx: UnsafeMutablePointer<AVCodecContext>
        let tbSec: Double
        let keepMarkup: Bool
        let assPlayRes: CGSize
        let assHeader: String?
        /// AE#1127: events the muxer left in the header; decoded like packets after the read loop.
        let headerEvents: [ASSHeaderEvent]
        let codedWidth: Int
        let codedHeight: Int

        let preparationPolicy: ExternalSubtitlePreparationPolicy?
        /// The sidecar's declared language, which picks the code page for SubRip text that is not UTF-8.
        /// Reads text that is not UTF-8 in the page its language names (`SubtitleTextCharset`).
        var textReader: SubtitleTextCharset.Reader
        var textBytes = 0
        var limitExceeded = false
        var decodeFailed = false
        var cues: [SubtitleCue] = []
        var nextID = 0
        /// #600: the plain-text reading of the same packets, kept beside the raw ASS lines when the
        /// caller asked for both. Nil otherwise, and always nil for a stream that keeps no markup
        /// (its `cues` already are that reading).
        var plainCues: [SubtitleCue]?
        /// Indices of image cues still "open" (PGS-style: ended by the next composition event).
        var pendingImageCueIndices: [Int] = []
        var lastPktPTS: Double = 0  // PTS anchor for flush events that have no packet of their own
        private var loggedZeroLengthDrop = false

        /// `languageHint` is the host's language for a file that declares none (a plain `.srt` never does).
        init(streamIndex: Int32, stream: UnsafeMutablePointer<AVStream>, preserveASSMarkup: Bool,
             alsoPlainText: Bool = false, preparationPolicy: ExternalSubtitlePreparationPolicy? = nil,
             languageHint: String? = nil) throws {
            guard let codecpar = stream.pointee.codecpar else {
                throw SubtitleDecoderError.streamIndexNotSubtitle(index: streamIndex)
            }

            // ASS/SSA script header is in codec extradata (mirrors Demuxer.trackInfo for embedded tracks).
            // Only surfaced under preserveASSMarkup; the raw event-line path is the only consumer.
            self.preparationPolicy = preparationPolicy
            let codecID = codecpar.pointee.codec_id
            if preparationPolicy != nil && ![AV_CODEC_ID_SUBRIP, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA].contains(codecID) {
                throw SubtitleDecoderError.unsupportedTextCodec
            }
            let isASS = codecID == AV_CODEC_ID_ASS || codecID == AV_CODEC_ID_SSA
            let keepMarkup = preserveASSMarkup && isASS
            var assHeader: String? = nil
            var headerEvents: [ASSHeaderEvent] = []
            var assPlayRes = SubtitleRectText.defaultASSPlayRes
            if let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
                let bytes = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
                // Strip NUL bytes: extradata is often NUL-terminated; libass parses C-string-style and a NUL hides everything after it.
                var header = String(data: bytes, encoding: .utf8)?
                    .replacingOccurrences(of: "\0", with: "")
                if isASS, let text = header {
                    (header, headerEvents) = ASSHeaderEvents.split(text)
                }
                if keepMarkup { assHeader = header }
                // #233: a real ASS script declares the space its \pos coordinates live in; without one
                // the line came from libavcodec's own conversion and uses the 384x288 default.
                if let header, let declared = SubtitleRectText.playRes(fromASSHeader: header) {
                    assPlayRes = declared
                }
            }

            guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
                throw SubtitleDecoderError.noDecoder
            }
            let ctx: UnsafeMutablePointer<AVCodecContext>
            do {
                ctx = try FFmpegDecoderContext.open(
                    codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxSubtitlePixels)
            } catch FFmpegDecoderContext.Failure.allocation {
                throw SubtitleDecoderError.codecOpenFailed(code: -1)
            } catch FFmpegDecoderContext.Failure.parameters(let code) {
                throw SubtitleDecoderError.codecOpenFailed(code: code)
            } catch FFmpegDecoderContext.Failure.open(let code) {
                throw SubtitleDecoderError.codecOpenFailed(code: code)
            }

            self.streamIndex = streamIndex
            self.codecCtx = ctx
            self.textReader = SubtitleTextCharset.Reader(
                language: SubtitleTextCharset.declaredLanguage(of: stream) ?? languageHint)
            let timeBase = stream.pointee.time_base
            self.tbSec = Double(timeBase.num) / Double(timeBase.den)
            self.keepMarkup = keepMarkup
            self.plainCues = keepMarkup && alsoPlainText ? [] : nil
            self.assPlayRes = assPlayRes
            self.assHeader = assHeader
            self.headerEvents = headerEvents
            self.codedWidth = Int(codecpar.pointee.width)
            self.codedHeight = Int(codecpar.pointee.height)
        }

        deinit {
            var local: UnsafeMutablePointer<AVCodecContext>? = codecCtx
            avcodec_free_context(&local)
        }

        // Under preserveASSMarkup: keep raw ASS event line (ASSScriptBuilder re-stamps timing); otherwise plain text.
        private func line(for rect: UnsafeMutablePointer<AVSubtitleRect>) -> String? {
            keepMarkup ? SubtitleRectText.rawASSLine(for: rect) : SubtitleRectText.plainText(for: rect)
        }

        /// The reading of one text rect without preserveASSMarkup.
        private func appendPlainText(of rect: UnsafeMutablePointer<AVSubtitleRect>, lines: inout [String],
                                     styledBodies: inout [SubtitleCue.Body], placement: inout SubtitleTextPlacement?) {
            if let assLine = SubtitleRectText.rawASSLine(for: rect),
               let parsed = SubtitleRectText.styledBody(fromASSEventLine: assLine, playRes: assPlayRes) {
                // #233: SRT and WebVTT sidecars reach libavcodec's ASS conversion too,
                // so their markup survives here. Unstyled cues stay .text and merge
                // with their siblings below, exactly as the plain path did.
                placement = placement ?? parsed.placement
                if case .text(let t) = parsed.body {
                    lines.append(t)
                } else {
                    styledBodies.append(parsed.body)
                }
            } else if let text = SubtitleRectText.plainText(for: rect) {
                lines.append(text)
            }
        }

        /// AE#1127: the header's events as packets on the stream's own time base.
        func decodeHeaderEvents(cancel: CancelFlag) {
            guard !headerEvents.isEmpty, tbSec > 0, let pkt = av_packet_alloc() else { return }
            defer {
                var p: UnsafeMutablePointer<AVPacket>? = pkt
                av_packet_free(&p)
            }
            for event in headerEvents {
                if limitExceeded || decodeFailed || cancel.isCancelled { return }
                guard let pts = SourceTimestampBounds.roundedTicks(event.startSeconds / tbSec),
                      av_new_packet(pkt, Int32(event.payload.count)) >= 0 else { continue }
                event.payload.withUnsafeBytes { raw in
                    if let base = raw.baseAddress, let dst = pkt.pointee.data {
                        memcpy(dst, base, event.payload.count)
                    }
                }
                pkt.pointee.pts = pts
                pkt.pointee.dts = pts
                pkt.pointee.duration = max(0, SourceTimestampBounds.roundedTicks(event.durationSeconds / tbSec) ?? 0)
                decode(packet: pkt)
                av_packet_unref(pkt)
            }
        }

        func decode(packet pkt: UnsafeMutablePointer<AVPacket>) {
            var sub = AVSubtitle()
            var gotSub: Int32 = 0
            let ret: Int32
            if let utf8 = textReader.reencodedPayload(of: pkt, codecID: codecCtx.pointee.codec_id) {
                ret = SubtitleTextCharset.decode(utf8, as: pkt, ctx: codecCtx, sub: &sub, gotSub: &gotSub)
            } else {
                ret = avcodec_decode_subtitle2(codecCtx, &sub, &gotSub, pkt)
            }
            if preparationPolicy != nil && ret < 0 { decodeFailed = true; return }
            guard ret >= 0, gotSub != 0 else { return }

            let pktPTS = pkt.pointee.pts == Int64.min
                ? 0.0
                : Double(pkt.pointee.pts) * tbSec
            lastPktPTS = pktPTS
            let startOffset = Double(sub.start_display_time) / 1000.0
            let endOffset = SubtitleEventEnd.offset(endDisplayTimeMs: sub.end_display_time,
                                                    packetDuration: pkt.pointee.duration,
                                                    timeBaseSeconds: tbSec,
                                                    startOffset: startOffset,
                                                    codecID: codecCtx.pointee.codec_id)
            if !loggedZeroLengthDrop,
               SubtitleEventEnd.isZeroLengthEvent(endDisplayTimeMs: sub.end_display_time,
                                                  packetDuration: pkt.pointee.duration,
                                                  codecID: codecCtx.pointee.codec_id) {
                loggedZeroLengthDrop = true
                SubtitleEventEnd.logFirstDrop(at: pktPTS + startOffset, path: "sidecar")
            }
            let startTime = pktPTS + startOffset
            let endTime = pktPTS + endOffset

            // Bitmap subtitles (external .sup / PGS sidecars, FFmpegBuild >= 2.1.3 sup demuxer):
            // a composition usually carries end_display_time == 0 and is ended by the NEXT
            // composition event (a new set or a clear packet), so clamp any still-open image
            // cues to this packet's PTS before appending the new ones. The 5 s fallback above
            // only survives for a final composition with no successor.
            for idx in pendingImageCueIndices where cues[idx].startTime < pktPTS && cues[idx].endTime > pktPTS {
                let open = cues[idx]
                cues[idx] = open.with(endTime: pktPTS)
            }
            pendingImageCueIndices.removeAll()

            var lines: [String] = []
            var images: [SubtitleImage] = []
            var styledBodies: [SubtitleCue.Body] = []
            var placement: SubtitleTextPlacement?
            var plainLines: [String] = []
            var plainStyledBodies: [SubtitleCue.Body] = []
            var plainPlacement: SubtitleTextPlacement?
            if sub.num_rects > 0, let rects = sub.rects {
                for i in 0..<Int(sub.num_rects) {
                    guard let rect = rects[i] else { continue }
                    if rect.pointee.type == SUBTITLE_BITMAP {
                        // The composition canvas is the codec's coded size (PGS: from the PCS).
                        if let image = EmbeddedSubtitleDecoder.imageForSubtitleRect(
                            rect, videoWidth: codedWidth, videoHeight: codedHeight
                        ) {
                            images.append(image)
                        }
                    } else if keepMarkup {
                        if let raw = line(for: rect) { lines.append(raw) }
                        if plainCues != nil {
                            appendPlainText(of: rect, lines: &plainLines, styledBodies: &plainStyledBodies,
                                            placement: &plainPlacement)
                        }
                    } else {
                        appendPlainText(of: rect, lines: &lines, styledBodies: &styledBodies, placement: &placement)
                    }
                }
            }
            avsubtitle_free(&sub)

            // #233: WebVTT cue settings never reach the ASS event line (the decoder drops
            // them), but the demuxer keeps them on the packet. An ASS `\an` / `\pos` still
            // wins, since that came from the payload itself.
            placement = placement ?? WebVTTCueSettings.placement(onPacket: pkt)
            // #600: the plain-text reading of the same event, emitted the way the branch below
            // emits it for a decode without preserveASSMarkup.
            if plainCues != nil, endTime > startTime {
                plainPlacement = plainPlacement ?? WebVTTCueSettings.placement(onPacket: pkt)
                let plainMerged = plainLines
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !plainMerged.isEmpty {
                    appendPlain(startTime: startTime, endTime: endTime, body: .text(plainMerged),
                                placement: plainPlacement)
                }
                for body in plainStyledBodies {
                    appendPlain(startTime: startTime, endTime: endTime, body: body, placement: plainPlacement)
                }
            }

            let merged = lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !merged.isEmpty && endTime > startTime {
                append(startTime: startTime, endTime: endTime, body: .text(merged), placement: placement)
            }
            if endTime > startTime {
                for body in styledBodies {
                    append(startTime: startTime, endTime: endTime, body: body, placement: placement)
                }
            }
            if endTime > startTime {
                for image in images {
                    pendingImageCueIndices.append(cues.count)
                    append(startTime: startTime, endTime: endTime, body: .image(image), placement: nil)
                }
            }
        }

        /// Flush ASS/SSA buffered events (old code decoded one event and discarded it, silently losing the last cue).
        /// Flushed events have no packet; use lastPktPTS as the timing anchor.
        func flush(cancel: CancelFlag) {
            while !cancel.isCancelled && !limitExceeded {
                var flushPkt = AVPacket()
                flushPkt.data = nil
                flushPkt.size = 0
                var flushSub = AVSubtitle()
                var gotFlush: Int32 = 0
                let flushRet = avcodec_decode_subtitle2(codecCtx, &flushSub, &gotFlush, &flushPkt)
                if preparationPolicy != nil && flushRet < 0 && flushRet != FFmpegErr.eof { decodeFailed = true; break }
                guard flushRet >= 0, gotFlush != 0 else { break }

                let startOffset = Double(flushSub.start_display_time) / 1000.0
                let endOffset = flushSub.end_display_time > 0
                    ? Double(flushSub.end_display_time) / 1000.0
                    : startOffset + SubtitleEventEnd.openEndedFallbackSeconds
                var lines: [String] = []
                var plainLines: [String] = []
                if flushSub.num_rects > 0, let rects = flushSub.rects {
                    for i in 0..<Int(flushSub.num_rects) {
                        guard let rect = rects[i] else { continue }
                        if let text = line(for: rect) {
                            lines.append(text)
                        }
                        if plainCues != nil, let text = SubtitleRectText.plainText(for: rect) {
                            plainLines.append(text)
                        }
                    }
                }
                avsubtitle_free(&flushSub)

                let merged = lines
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let startTime = lastPktPTS + startOffset
                let endTime = lastPktPTS + endOffset
                if !merged.isEmpty && endTime > startTime {
                    append(startTime: startTime, endTime: endTime, body: .text(merged), placement: nil)
                }
                let plainMerged = plainLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !plainMerged.isEmpty && endTime > startTime {
                    appendPlain(startTime: startTime, endTime: endTime, body: .text(plainMerged), placement: nil)
                }
            }
        }

        private func append(startTime: Double, endTime: Double,
                            body: SubtitleCue.Body, placement: SubtitleTextPlacement?) {
            if let preparationPolicy {
                let count: Int
                switch body {
                case .text(let value): count = value.utf8.count
                case .richText(let runs): count = runs.reduce(0) { $0 + $1.text.utf8.count }
                case .image: limitExceeded = true; return
                }
                guard !limitExceeded, cues.count < preparationPolicy.maximumCueCount, count <= preparationPolicy.maximumCueBytes,
                      count <= preparationPolicy.maximumTextBytes - textBytes,
                      startTime.isFinite, endTime.isFinite, startTime >= 0, endTime > startTime else {
                    limitExceeded = true; return
                }
                textBytes += count
            }
            cues.append(SubtitleCue(id: nextID, startTime: startTime, endTime: endTime,
                                    body: body, placement: placement))
            nextID += 1
        }

        /// The plain-text reading has no resource policy of its own: only the load-time store fill
        /// asks for it, and that decode runs without one.
        private func appendPlain(startTime: Double, endTime: Double,
                                 body: SubtitleCue.Body, placement: SubtitleTextPlacement?) {
            guard let count = plainCues?.count else { return }
            plainCues?.append(SubtitleCue(id: count, startTime: startTime, endTime: endTime,
                                          body: body, placement: placement))
        }

        var result: SidecarDecodeResult {
            SidecarDecodeResult(cues: cues.sortedByStart(\.startTime), assHeader: assHeader,
                                plainCues: plainCues?.sortedByStart(\.startTime))
        }
    }

    // MARK: - Synchronous core

    private static func decodeFileSync(
        url: URL, httpHeaders: [String: String],
        preserveASSMarkup: Bool, alsoPlainText: Bool, requested: [Int32?]?, idleTimeout: TimeInterval,
        cancel: CancelFlag, preparationPolicy: ExternalSubtitlePreparationPolicy?,
        sequentialSource: Bool, keepsBitmapPackets: Bool = false, languages: [String?] = []
    ) throws -> [SidecarDecodeResult] {
        if let preparationPolicy {
            #if DEBUG
            preparedFileValidationObserverForTesting?(url)
            #endif
            try preparationPolicy.validateFile(url)
        }
        let isHTTP = url.scheme == "http" || url.scheme == "https"

        var formatContext: UnsafeMutablePointer<AVFormatContext>?
        var avioReader: AVIOReader?

        if isHTTP {
            let reader = AVIOReader(url: url, extraHeaders: httpHeaders, sequentialOnly: sequentialSource,
                                    streamIdleTimeout: idleTimeout)
            // Register BEFORE open(): open does a synchronous network probe (up to ~60 s on stalled origins);
            // cancellation during the probe must abort via markClosed rather than waiting for timeout (#32).
            cancel.register(reader)
            try reader.open()
            avioReader = reader
            guard let ctx = avformat_alloc_context() else {
                reader.close()
                throw SubtitleDecoderError.openFailed(code: -1)
            }
            ctx.pointee.pb = reader.context
            // Assign formatContext only after a successful open: avformat_open_input frees the
            // supplied context and NULLs its pointer on failure, so an early assignment would
            // leave a dangling pointer for the defer to double-close (mirrors Demuxer.swift).
            var ctxPtr: UnsafeMutablePointer<AVFormatContext>? = ctx
            let ret = avformat_open_input(&ctxPtr, nil, nil, nil)
            guard ret == 0 else {
                reader.close()
                throw SubtitleDecoderError.openFailed(code: ret)
            }
            formatContext = ctxPtr
        } else {
            var ctx: UnsafeMutablePointer<AVFormatContext>?
            let urlString = url.isFileURL ? url.path : url.absoluteString
            var options: OpaquePointer?
            defer { av_dict_free(&options) }
            var inputFormat: UnsafePointer<AVInputFormat>?
            if preparationPolicy != nil {
                guard url.isFileURL else { throw SubtitleDecoderError.unsupportedTextCodec }
                let name: String
                switch url.pathExtension.lowercased() {
                case "srt": name = "srt"
                case "vtt": name = "webvtt"
                case "ass", "ssa": name = "ass"
                default: throw SubtitleDecoderError.unsupportedTextCodec
                }
                inputFormat = av_find_input_format(name)
                guard inputFormat != nil else { throw SubtitleDecoderError.unsupportedTextCodec }
                av_dict_set(&options, "protocol_whitelist", "file", 0)
            }
            let ret = avformat_open_input(&ctx, urlString, inputFormat, &options)
            guard ret == 0, ctx != nil else {
                throw SubtitleDecoderError.openFailed(code: ret)
            }
            formatContext = ctx
        }

        defer {
            if formatContext != nil {
                avformat_close_input(&formatContext)
            }
            avioReader?.close()
        }

        guard let fmt = formatContext else {
            throw SubtitleDecoderError.openFailed(code: -1)
        }

        let probeRet = avformat_find_stream_info(fmt, nil)
        guard probeRet >= 0 else {
            throw SubtitleDecoderError.openFailed(code: probeRet)
        }

        // Probe defensively; sidecars usually have one stream at index 0 but containers can have extras.
        let firstSubtitleStream = firstSubtitleStreamIndex(in: fmt)
        // #266: resolve each request to an absolute stream index. Keep the positional mapping so
        // the caller gets one result per request even when several requests share a stream.
        let resolved: [Int32] = try (requested ?? [nil]).map { request in
            guard let request else {
                guard let first = firstSubtitleStream else { throw SubtitleDecoderError.noSubtitleStream }
                return first
            }
            guard request >= 0, request < Int32(fmt.pointee.nb_streams),
                  let stream = fmt.pointee.streams[Int(request)],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
            else { throw SubtitleDecoderError.streamIndexNotSubtitle(index: request) }
            return request
        }

        var decodersByStream: [Int32: StreamDecode] = [:]
        // #921: bitmap streams read into packets instead, never decoded here.
        var bitmapSources: [Int32: SidecarBitmapSource] = [:]
        // Registered after the avformat_close_input defer, so LIFO runs it FIRST: the codec
        // contexts go before the format context, matching the pre-#266 defer order. Covers the
        // throwing paths below too.
        defer { decodersByStream.removeAll() }
        // The first language the host gave for a stream, so a repeated index still decodes once.
        var languageHints: [Int32: String] = [:]
        for (position, index) in resolved.enumerated() where position < languages.count {
            if languageHints[index] == nil, let language = languages[position] { languageHints[index] = language }
        }
        for index in resolved where decodersByStream[index] == nil && bitmapSources[index] == nil {
            guard let stream = fmt.pointee.streams[Int(index)] else {
                throw SubtitleDecoderError.streamIndexNotSubtitle(index: index)
            }
            if keepsBitmapPackets, preparationPolicy == nil,
               let source = SidecarBitmapSource(stream: stream) {
                bitmapSources[index] = source
                continue
            }
            decodersByStream[index] = try StreamDecode(
                streamIndex: index, stream: stream, preserveASSMarkup: preserveASSMarkup,
                alsoPlainText: alsoPlainText, preparationPolicy: preparationPolicy,
                languageHint: languageHints[index])
        }

        var reachedEOF = false
        while !cancel.isCancelled {
            var pktPtr: UnsafeMutablePointer<AVPacket>? = trackedPacketAlloc()
            guard let pkt = pktPtr else { break }
            let readRet = av_read_frame(fmt, pkt)
            if readRet < 0 {
                trackedPacketFree(&pktPtr)
                if preparationPolicy != nil && readRet != FFmpegErr.eof { throw SubtitleDecoderError.openFailed(code: readRet) }
                reachedEOF = readRet == FFmpegErr.eof
                break
            }

            let decoder = decodersByStream[pkt.pointee.stream_index]
            let bitmapSource = bitmapSources[pkt.pointee.stream_index]
            if decoder != nil || bitmapSource != nil,
               let stream = fmt.pointee.streams[Int(pkt.pointee.stream_index)] {
                // Audit FEA-101 / SUB-105: this loop reads libavformat directly, past Demuxer's bound.
                SourceTimestampBounds.sanitize(pkt, timeBase: stream.pointee.time_base)
                decoder?.decode(packet: pkt)
                bitmapSource?.harvest(packet: pkt, timeBase: stream.pointee.time_base)
            }

            av_packet_unref(pkt)
            trackedPacketFree(&pktPtr)
            if preparationPolicy != nil && decodersByStream.values.contains(where: { $0.decodeFailed }) {
                throw SubtitleDecoderError.openFailed(code: -1)
            }
            if decodersByStream.values.contains(where: { $0.limitExceeded }) {
                throw SubtitleDecoderError.textLimitExceeded
            }
        }

        for decoder in decodersByStream.values {
            decoder.decodeHeaderEvents(cancel: cancel)
            decoder.flush(cancel: cancel)
            if decoder.limitExceeded { throw SubtitleDecoderError.textLimitExceeded }
            if preparationPolicy != nil && decoder.decodeFailed { throw SubtitleDecoderError.openFailed(code: -1) }
        }
        if preparationPolicy != nil && cancel.isCancelled { throw CancellationError() }
        if reachedEOF { bitmapSources.values.forEach { $0.finishReading() } }

        let results = resolved.compactMap { index in
            decodersByStream[index]?.result
                ?? bitmapSources[index].map { SidecarDecodeResult(cues: [], assHeader: nil, bitmapSource: $0) }
        }
        // A cancelled decode is the caller's doing; decodeBlocking reports it as such.
        if cancel.isCancelled { return results }
        // Only a source failure is a truncation; a demux error on a body that arrived whole would
        // read the same on every refetch. Text demuxers (SRT, WebVTT, ASS) read the whole body at
        // open and stop quietly at a read error, so av_read_frame then ends the queue with a clean
        // EOF. The AVIO context keeps the read error either way, and the relay reports a body it
        // saw broken off.
        if let ioError = fmt.pointee.pb?.pointee.error, ioError < 0 {
            throw SubtitleDecoderError.truncated(partial: results, code: ioError)
        }
        if cancel.didFailSource {
            throw SubtitleDecoderError.truncated(partial: results, code: FFmpegErr.eio)
        }
        return results
    }

    private static func firstSubtitleStreamIndex(in fmt: UnsafeMutablePointer<AVFormatContext>) -> Int32? {
        for i in 0..<Int(fmt.pointee.nb_streams) {
            guard let stream = fmt.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar
            else { continue }
            if codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE {
                return Int32(i)
            }
        }
        return nil
    }

}
