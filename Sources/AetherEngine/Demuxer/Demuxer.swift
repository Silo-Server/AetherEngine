import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation
import os

/// Stages an `open()` reports as each boundary completes (#361).
enum DemuxerOpenStage: Sendable { case sourceOpened, containerOpened, streamsProbed }

/// Open-time tuning for `Demuxer` and its `AVIOReader`.
struct DemuxerOpenProfile: Sendable {
    var probesize: Int64, maxAnalyzeDuration: Int64
    var fpsProbeSize: Int32? = nil
    var avioPrefetch: Bool, avioChunkSize: Int, avioRequestTimeout: TimeInterval, avioMaxRetries: Int, skipStreamInfo: Bool
    var boundedInitialFetch: Int64? = nil
    var avioSequentialOnly = false, avioHeldConnection = false, skipsAttachments = false, avioPrefetchesTrailingIndex = false
    var declaredDurationSeconds: Double? = nil
    var readerLabel = "pump"
    var sourceOpenPolicy = SourceOpenPolicy()
    var avioDetourBlockCap: TimeInterval? = nil
    var avioTailPrefetchBytes: Int? = nil
    var avioSourceIdentity: String? = nil
    var diagnosticContext: SourceNetworkDiagnostics.Context? = nil
    var requestHeaders: RequestHeaderStore? = nil
    var liveReopenURL: (@Sendable (URL) -> URL?)? = nil
    var untaggedVideoColor: UntaggedVideoColor = .standard
    var decryption: ClearKeyDecryption? = nil
    var checksDecryptionKey = true, auditsRecordlessDolbyVision = true
    private func setting<T>(_ kp: WritableKeyPath<Self, T>, to value: T) -> Self { var c = self; c[keyPath: kp] = value; return c }
    func withUntaggedVideoColor(_ a: UntaggedVideoColor) -> Self { setting(\.untaggedVideoColor, to: a) }
    func withDecryption(_ keys: ClearKeyDecryption?) -> Self { setting(\.decryption, to: keys) }
    func withoutDecryptionKeyCheck() -> Self { setting(\.checksDecryptionKey, to: false) }
    func withLiveReopenURL(_ p: (@Sendable (URL) -> URL?)?) -> Self { setting(\.liveReopenURL, to: p) }
    func withSourceOpenPolicy(_ p: SourceOpenPolicy) -> Self { setting(\.sourceOpenPolicy, to: p) }
    func withDetourBlockCap(_ s: TimeInterval?) -> Self { setting(\.avioDetourBlockCap, to: s) }
    func withTailPrefetchBytes(_ n: Int?) -> Self { setting(\.avioTailPrefetchBytes, to: n) }
    func withSourceIdentity(_ id: String?) -> Self { setting(\.avioSourceIdentity, to: id) }
    func withDiagnosticContext(_ c: SourceNetworkDiagnostics.Context?) -> Self { setting(\.diagnosticContext, to: c) }
    func withRequestHeaders(_ s: RequestHeaderStore?) -> Self { setting(\.requestHeaders, to: s) }
    func withReaderLabel(_ l: String) -> Self { setting(\.readerLabel, to: l) }
    func withHeldSourceConnection(_ h: Bool) -> Self { setting(\.avioHeldConnection, to: h) }
    func skippingAttachments(_ skip: Bool = true) -> Self { setting(\.skipsAttachments, to: skip) }
    func prefetchingTrailingIndex() -> Self { setting(\.avioPrefetchesTrailingIndex, to: true) }
    func withProbeBudget(probesize: Int64?, maxAnalyzeDuration: Int64?) -> Self {
        var c = self
        if let probesize { c.probesize = probesize }
        if let maxAnalyzeDuration { c.maxAnalyzeDuration = maxAnalyzeDuration }
        return c
    }
    func withSequentialOrigin(_ sequential: Bool, declaredDuration: Double?) -> Self {
        var c = self; c.avioSequentialOnly = sequential
        if let declaredDuration { c.declaredDurationSeconds = declaredDuration }
        return c
    }
    static let playback = DemuxerOpenProfile(
        probesize: 50 * 1024 * 1024, maxAnalyzeDuration: 60 * 1_000_000,
        avioPrefetch: true, avioChunkSize: 4 * 1024 * 1024, avioRequestTimeout: 35, avioMaxRetries: 3, skipStreamInfo: false)
    static let livePlayback = playback.withProbeBudget(probesize: nil, maxAnalyzeDuration: 15 * 1_000_000).setting(\.fpsProbeSize, to: 6)
    static let liveHLSAudioIngest = playback.withProbeBudget(probesize: 8 * 1024 * 1024, maxAnalyzeDuration: 5 * 1_000_000).setting(\.fpsProbeSize, to: 6)
    static let stillExtraction = DemuxerOpenProfile(
        probesize: 2 * 1024 * 1024, maxAnalyzeDuration: 2 * 1_000_000,
        avioPrefetch: false, avioChunkSize: 1 * 1024 * 1024, avioRequestTimeout: 8, avioMaxRetries: 1,
        skipStreamInfo: false, skipsAttachments: true, readerLabel: "extract", auditsRecordlessDolbyVision: false
    ).withoutDecryptionKeyCheck()
    static let iFrameSideDemuxer = stillExtraction.withReaderLabel("iframe")
    static let labelsWithoutCompositionRepair: Set<String> = [stillExtraction.readerLabel, iFrameSideDemuxer.readerLabel]
    static let restartReopen = playback.withProbeBudget(probesize: 4 * 1024 * 1024, maxAnalyzeDuration: 5 * 1_000_000)
        .setting(\.boundedInitialFetch, to: 8 * 1024 * 1024).skippingAttachments(true).withoutDecryptionKeyCheck()
    static let attachmentSideReader = playback.setting(\.skipStreamInfo, to: true).skippingAttachments(false)
        .setting(\.auditsRecordlessDolbyVision, to: false).withReaderLabel("attachments")
    static func subtitleSideDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?) -> Self {
        playback.withProbeBudget(probesize: min(callerProbesize ?? (4 * 1024 * 1024), 4 * 1024 * 1024),
                                 maxAnalyzeDuration: min(callerMaxAnalyzeDuration ?? (5 * 1_000_000), 5 * 1_000_000))
            .setting(\.skipStreamInfo, to: true).skippingAttachments(true).withReaderLabel("subs")
    }
    static func atmosConfirmationDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?) -> Self {
        subtitleSideDemuxer(callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration)
    }
    static func dolbyVisionRecordAuditDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?) -> Self {
        subtitleSideDemuxer(callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration)
    }
}

/// AVFormatContext wrapper. HTTP(S) uses custom AVIO via URLSession; file:// uses FFmpeg's file protocol.
/// `readPacket()` and `seek()` serialize through `accessLock` to prevent demuxer concurrency crashes.
public final class Demuxer: @unchecked Sendable {
    private var formatContext: UnsafeMutablePointer<AVFormatContext>? {
        didSet { spanLatchLock.withLock { containerSpanLatch = nil } }
    }
    private let accessLock = NSLock(), spanLatchLock = NSLock(), providerLock = NSLock(), closeRequestLock = NSLock()
    private var containerSpanLatch: Double?, _avioProvider: AVIOProvider?, _ownedSourceReader: IOReader?
    private var pendingDASHOpener: DASHSourceOpener?, pendingDiscOpen: HTTPDiscIOReader.OpenHandle?
    private var closeRequested = false, openProfile: DemuxerOpenProfile = .playback
    private(set) var openTransportFailureCode: Int?, fragmentIndexTrimCount = 0
    private(set) var attachedPictureStreamsReclassified = 0, unnamedAttachmentsParked = 0
    private(set) var foldsBluRayDolbyVisionLayers = false, timestampSeekUnreliable = false
    private(set) var probeReport: ProbeReport?, fragmentRandomAccess: FragmentedMP4RandomAccess?
    private weak var fragmentedSegmentSource: FragmentedSegmentBoundarySource?
    var onResourceTeardownForTesting: (@Sendable (_ onMainThread: Bool) -> Void)?
    var onOpenProgress: (@Sendable (DemuxerOpenStage) -> Void)?
    private var avioProvider: AVIOProvider? {
        get { providerLock.withLock { _avioProvider } }
        set { providerLock.withLock { _avioProvider = newValue } }
    }
    private var isCloseRequested: Bool { closeRequestLock.withLock { closeRequested } }
    private func adoptOwnedSourceReader(_ reader: IOReader) {
        let prev: IOReader? = providerLock.withLock { defer { _ownedSourceReader = reader }; return _ownedSourceReader }
        prev?.close()
    }
    private func releaseOwnedSourceReader() {
        let prev: IOReader? = providerLock.withLock { defer { _ownedSourceReader = nil }; return _ownedSourceReader }
        prev?.close()
    }
    private func cancelOwnedSourceReader() {
        let (r, dash, disc) = providerLock.withLock { (_ownedSourceReader, pendingDASHOpener, pendingDiscOpen) }
        r?.cancel(); dash?.cancel(); disc?.cancel()
    }
    // Leaf lock + cached stream table/track snapshot (audit NAT-7 / DMX-108): main-actor lookups never block on I/O.
    private let streamTableLock = NSCondition()
    private var streamTable: [UnsafeMutablePointer<AVStream>] = [], streamTableSize = 0, streamUsers = 0
    private struct TrackSnapshot {
        var videoStreamIndex: Int32 = -1, audioStreamIndex: Int32 = -1, firstAudioStreamIndexByType: Int32 = -1
        var audioTracks: [TrackInfo] = [], subtitleTracks: [TrackInfo] = []
        var subtitleStreamIndices: Set<Int32> = [], splitDisplaySetSubtitleStreamIndices: Set<Int32> = []
    }
    private var trackSnapshot = TrackSnapshot()
    private var auditSource: (url: URL, headers: [String: String])?, openRequestHeaders: [String: String] = [:]
    private var compositionRepair: (any H264TimestampRepairSession)?, compositionRepairEvaluated = false
    private var keepsUnnamedDataDiscarded = false, peekedPackets: [UnsafeMutablePointer<AVPacket>] = []
    private var aviMPEG4CacheTimingStreams: Set<Int32> = [], generatedPTSStreams: Set<Int32> = []
    private var openStartedAt: DispatchTime?, openStageTimes: [DemuxerOpenStage: DispatchTime] = [:]
    private var implausibleTimestampLogged = false
    private let interrupt = DemuxInterrupt()
    private let assHeaderSplitLock = NSLock()
    private var assHeaderSplits: [Int: (extradata: Data, header: String?, events: [ASSHeaderEvent])] = [:]
    func usesAVIMPEG4CacheTiming(at index: Int32) -> Bool { streamTableLock.withLock { aviMPEG4CacheTimingStreams.contains(index) } }
    func canByteEstimate(knownDuration: Double) -> Bool { knownDuration > 0 && accessLock.withLock { avioProvider?.resolvedByteSize != nil } }
    var resolvedSourceByteSize: Int64? { accessLock.withLock { avioProvider?.resolvedByteSize } }
    var avioBytesFetched: Int64 { avioProvider?.cumulativeBytesFetched ?? 0 }
    var avioFirstDataSeconds: Double? { avioProvider?.firstDataSeconds }
    var isSourceSeekable: Bool { avioProvider?.isSeekable ?? true }
    var canJoinDolbyVisionEnhancementLayer: Bool { accessLock.withLock { doviLayers != nil } }
    var joinsDolbyVisionEnhancementLayer: Bool { accessLock.withLock { doviJoinsEnhancement } }
    var readsSourceDirectly: Bool { avioProvider == nil }
    func leaveLink(_ leaves: Bool) { (avioProvider as? AVIOReader)?.leaveLink(leaves) }
    func capSourceRangeSize(_ bytes: Int?) { (avioProvider as? AVIOReader)?.setRangeSizeCap(bytes) }
    var lastUnplannedSourceReconnectAt: Date? { (avioProvider as? AVIOReader)?.lastUnplannedReconnectAt }
    var ioWindowDiagnostics: (windowBytes: Int, aheadBytes: Int, parked: Bool)? { (avioProvider as? AVIOReader)?.windowDiagnostics }
    var onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)? { didSet { (avioProvider as? AVIOReader)?.onNetworkPhaseChanged = onNetworkPhaseChanged } }
    var playIntentProvider: (@Sendable () -> Bool)? { didSet { (avioProvider as? AVIOReader)?.playIntentProvider = playIntentProvider } }
    private func beginOpenTiming() { openStartedAt = .now(); openStageTimes = [:]; probeReport = nil }
    private func reportOpenStage(_ stage: DemuxerOpenStage) {
        openStageTimes[stage] = .now(); onOpenProgress?(stage)
        if stage == .streamsProbed { emitOpenTimings(outcome: nil) }
    }
    private func emitOpenTimings(outcome: String?) {
        guard openProfile.readerLabel != DemuxerOpenProfile.stillExtraction.readerLabel, !openProfile.skipStreamInfo,
              let start = openStartedAt else { return }
        openStartedAt = nil
        func ms(_ a: DispatchTime?, _ b: DispatchTime?) -> String {
            guard let a, let b, b.uptimeNanoseconds >= a.uptimeNanoseconds else { return "-" }
            return "\((b.uptimeNanoseconds - a.uptimeNanoseconds) / 1_000_000)ms"
        }
        let src = openStageTimes[.sourceOpened], cont = openStageTimes[.containerOpened]
        let probed = openStageTimes[.streamsProbed] ?? (outcome == nil ? nil : .now())
        EngineLog.emitLazy(
            "[Demuxer] open timings (\(openProfile.readerLabel)): connect \(ms(start, src)), "
            + "open_input \(ms(src ?? start, cont)), find_stream_info \(ms(cont, probed)), total \(ms(start, probed)); "
            + "\(formatContext.map { Int($0.pointee.nb_streams) } ?? 0) stream(s), probesize \(openProfile.probesize / 1_048_576) MiB, "
            + "analyzeduration \(openProfile.maxAnalyzeDuration / 1_000_000) s"
            + (probeReport.map { "; \($0.logFields)" } ?? "") + (outcome.map { "; \($0)" } ?? ""), category: .demux)
    }

    // MARK: - Disc Titles, Chapters & Dolby Vision Layers

    private(set) var discTitles: [DiscTitle] = [], selectedDiscTitleIndex = 0, discStreamLanguages: [Int: String] = [:]
    private var discSubpictureStreamIDs: [Int]?, subpictureAssemblers: [Int32: DVDSubpictureAssembler] = [:]
    private var doviLayers: SeparateDolbyVisionLayers?, doviBaseFraming: VideoNALFraming = .annexB, doviEnhancementFraming: VideoNALFraming = .annexB
    private var doviEnhancementParameterSets: [[UInt8]] = [], doviJoinsEnhancement = false, doviOriginalBaseExtradata: [UInt8]?
    private var doviJoin = DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>(), doviJoinNeedsParameterSets = true
    private var doviPairing = DolbyVisionLayerPairing<UnsafeMutablePointer<AVPacket>>(
        tolerance: DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>.timeToleranceMicros)
    private var doviUnpairedBase = 0
    private var clipTimeline: [ClipSpan] = [], lastClipIndex = 0, lastReadClipIdx = -1, discSeekTable: DiscSeekTable?
    private var clipBase0Sec: Double = .nan, clipResolvedShiftSec: [Double] = [], dvdCellFold = false, dvdTimeMap: DVDTimeMap?
    private var diagLastLoggedClipIndex = -1, diagPrevFoldedSec: Double = .nan
    private func adoptDiscInfo(_ info: DiscInfo) {
        discTitles = info.titles; selectedDiscTitleIndex = info.selectedTitleIndex
        discStreamLanguages = info.selectedTitle?.streamLanguages ?? [:]
        discSubpictureStreamIDs = info.selectedTitle?.dvdSubpictureStreamIDs
        clipTimeline = info.clipTimeline; discSeekTable = info.seekTable; dvdTimeMap = info.dvdTimeMap
        dvdCellFold = info.formatHint == "mpeg" && !info.clipTimeline.isEmpty
        lastClipIndex = 0; lastReadClipIdx = -1; clipBase0Sec = .nan
        clipResolvedShiftSec = info.clipTimeline.isEmpty ? [] : [0] + Array(repeating: Double.nan, count: info.clipTimeline.count - 1)
        diagLastLoggedClipIndex = -1; diagPrevFoldedSec = .nan
    }
    private func normalizedTimestamp(_ ts: Int64, pos: Int64, timeBase: AVRational) -> Int64? {
        guard ts != Int64.min, !clipTimeline.isEmpty else { return ts }
        let idx = ClipSpan.index(forPos: pos, in: clipTimeline, fallback: lastClipIndex)
        lastClipIndex = idx
        return Self.foldedIndexTimestamp(ts, subtractSeconds: clipTimeline[idx].predictedShiftSec, timeBase: timeBase)
    }
    static func foldedIndexTimestamp(_ ts: Int64, subtractSeconds sub: Double, timeBase: AVRational) -> Int64? {
        guard sub != 0, timeBase.num > 0, timeBase.den > 0 else { return ts }
        let subTicks = (sub * Double(timeBase.den) / Double(timeBase.num)).rounded()
        guard subTicks.isFinite, abs(subTicks) < Self.maxPlausibleIndexTicks else { return nil }
        let (folded, overflow) = ts.subtractingReportingOverflow(Int64(subTicks))
        return overflow ? nil : folded
    }
    static func offsetIndexTimestamp(_ ts: Int64, by offset: Int64?) -> Int64? {
        guard let offset else { return ts }
        let (placed, overflow) = ts.addingReportingOverflow(offset)
        return overflow ? nil : placed
    }
    static func isPlausibleIndexTimestamp(_ ts: Int64, timeBase: AVRational) -> Bool {
        timeBase.num > 0 && timeBase.den > 0 && SourceTimestampBounds.plausible(ts, timeBase: timeBase) != Int64.min
    }
    static let maxPlausibleIndexTicks = Double(SourceTimestampBounds.demuxedMagnitude)
    nonisolated static let avTimeBase = AVRational(num: 1, den: AV_TIME_BASE)
    nonisolated static func ticks(forSeconds seconds: Double, timeBase: AVRational) -> Int64? {
        guard timeBase.num > 0, timeBase.den > 0 else { return nil }
        let ticks = seconds * Double(timeBase.den) / Double(timeBase.num)
        return (ticks.isFinite && abs(ticks) < maxPlausibleIndexTicks) ? Int64(ticks) : nil
    }
    var isDiscSource: Bool { !discTitles.isEmpty }
    func discTitleInfos() -> [TitleInfo] { discTitles.map { $0.titleInfo() } }
    func discChapterInfos() -> [ChapterInfo] { discTitles.chapterInfos(selectedIndex: selectedDiscTitleIndex) }
    var selectedDiscTitleID: Int? { discTitles.indices.contains(selectedDiscTitleIndex) ? discTitles[selectedDiscTitleIndex].id : nil }
    var selectedDiscTitleDurationSeconds: Double? {
        guard discTitles.indices.contains(selectedDiscTitleIndex) else { return nil }
        let ticks = discTitles[selectedDiscTitleIndex].durationTicks
        return ticks > 0 ? Double(ticks) / discTickRate : nil
    }
    static func effectiveDurationSeconds(discTitle: Double?, container: Double) -> Double {
        (discTitle.flatMap { $0 > 0 ? $0 : nil }) ?? container
    }
    static func effectiveDurationSeconds(declared: Double?, readerDuration: Double?, discTitle: Double?, container: Double) -> Double {
        let resolved = (declared.flatMap { $0 > 0 ? $0 : nil })
            ?? (readerDuration.flatMap { $0 > 0 ? $0 : nil })
            ?? effectiveDurationSeconds(discTitle: discTitle, container: container)
        return (resolved.isFinite && resolved > 0) ? min(resolved, MediaDurationCeiling.seconds) : 0
    }

    // MARK: - Opening Sources

    func open(
        url: URL, extraHeaders: [String: String] = [:], profile: DemuxerOpenProfile = .playback,
        isLive: Bool = false, selectTitleID: Int? = nil, selectPlaylist: String? = nil
    ) throws {
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        openProfile = profile; openRequestHeaders = extraHeaders; beginOpenTiming()
        auditSource = isLive ? nil : (url, extraHeaders)
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            try openHTTP(url: url, extraHeaders: extraHeaders, isLive: isLive, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist)
        } else if !isLive, Self.isLocalDASHManifest(url) {
            try openDASH(manifestURL: url, extraHeaders: extraHeaders)
        } else if url.isFileURL, let fileReader = FileIOReader(url: url),
                  let discInfo = try DiscReader.wrap(fileReader, selectTitleID: selectTitleID,
                                                     selectPlaylist: selectPlaylist, cacheKey: url.absoluteString) {
            try openDiscBridge(discInfo, stream: discInfo.reader, isLive: isLive, ownsStream: false)
        } else {
            try openLocal(url: url)
        }
    }
    func open(
        reader: IOReader, formatHint: String? = nil, profile: DemuxerOpenProfile = .playback,
        isLive: Bool = false, selectTitleID: Int? = nil, selectPlaylist: String? = nil, discCacheKey: String? = nil
    ) throws {
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        openProfile = profile; openRequestHeaders = [:]; beginOpenTiming(); auditSource = nil
        let counted = reader as? ProbeIOReader
        let scan = counted.flatMap { probe in probe.discDirectory.map { probe.countingScan(of: $0) } }
        let folder: DiscDirectoryReader? = scan ?? reader as? DiscDirectoryReader
        let wrapped = try (folder ?? (reader.discImageProbeEnabled ? reader : nil)).flatMap {
            try DiscReader.wrap($0, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: discCacheKey)
        }
        scan?.endScan()
        if let discInfo = wrapped {
            var stream = discInfo.reader
            if folder != nil {
                adoptOwnedSourceReader(discInfo.reader)
                if let counted { stream = counted.counting(discInfo.reader) }
            }
            try openDiscBridge(discInfo, stream: stream, isLive: isLive, ownsStream: folder != nil)
            return
        }
        let source = (reader as? ProbeIOReader)?.wrappedReader ?? reader
        var hint = formatHint
        if let ingest = source as? LiveIngestSourceInfo,
           let resolved = ingest.resolveSegmentFormatHint(abortingWhen: { self.isCloseRequested }) {
            if resolved != formatHint {
                EngineLog.emitLazy("[Demuxer] live ingest names its own demuxer: \(resolved) (hint was \(formatHint ?? "nil"))", category: .demux)
            }
            hint = resolved
        }
        let bridge = CustomIOReaderBridge(reader: reader, preservesSourcePosition: isLive,
                                          declaresForwardOnly: hint == "mp4" && source is FragmentedSegmentBoundarySource)
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        try openWithProvider(bridge, inputFormat: hint.flatMap { av_find_input_format($0) }, isLive: isLive)
        if let fragmented = source as? FragmentedSegmentBoundarySource, isFragmentedMP4Container { fragmentedSegmentSource = fragmented }
    }
    private func openDiscBridge(_ discInfo: DiscInfo, stream: IOReader, isLive: Bool, ownsStream: Bool) throws {
        adoptDiscInfo(discInfo); auditSource = nil
        do { try openWithProvider(CustomIOReaderBridge(reader: stream, preservesSourcePosition: isLive),
                                  inputFormat: av_find_input_format(discInfo.formatHint), isLive: isLive) }
        catch { if ownsStream { releaseOwnedSourceReader() }; throw error }
    }
    private func openLocal(url: URL) throws {
        var ctx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let allocated = ctx else { throw DemuxerError.openFailed(code: -1) }
        applyProbeBudget(allocated)
        var opts: OpaquePointer? = nil
        Self.applyDemuxerOptions(&opts, skipAttachments: openProfile.skipsAttachments, decryption: openProfile.decryption)
        let ret = avformat_open_input(&ctx, url.isFileURL ? url.path : url.absoluteString, nil, &opts)
        av_dict_free(&opts)
        guard ret == 0, let openedCtx = ctx else { throw DemuxerError.openFailed(code: ret) }
        formatContext = openedCtx; reportOpenStage(.containerOpened)
        try finishOpen(openedCtx, isProviderBacked: false)
    }
    static func isDiscImageURL(_ url: URL) -> Bool {
        ["iso", "img", "udf"].contains(url.pathExtension.lowercased()) || DiscImageMediaType.isKnownDiscImage(url)
    }
    static func isDASHManifestURL(_ url: URL) -> Bool { url.pathExtension.lowercased() == "mpd" }
    static func isLocalDASHManifest(_ url: URL) -> Bool { url.isFileURL && isDASHManifestURL(url) }
    private func openHTTP(url: URL, extraHeaders: [String: String], isLive: Bool = false, selectTitleID: Int? = nil, selectPlaylist: String? = nil) throws {
        if !isLive, Self.isDASHManifestURL(url) { try openDASH(manifestURL: url, extraHeaders: extraHeaders); return }
        let triedDisc = !isLive && Self.isDiscImageURL(url)
        if triedDisc {
            if try openHTTPDiscImage(url: url, extraHeaders: extraHeaders, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist) { return }
            DiscImageMediaType.forgetDiscImage(url)
        }
        do {
            try openHTTPStream(url: url, extraHeaders: extraHeaders, isLive: isLive, routesDiscMediaType: !isLive && !triedDisc)
        } catch AVIOReaderError.discImageMediaType {
            EngineLog.emitLazy("[Demuxer] AE#860: source declared a disc image type or volume signature; trying disc adapter", category: .demux)
            let openedDisc: Bool
            do { openedDisc = try openHTTPDiscImage(url: url, extraHeaders: extraHeaders, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist) }
            catch let error as DiscError { EngineLog.emitLazy("[Demuxer] AE#860: \(error) behind the hint", category: .demux); openedDisc = false }
            if openedDisc { DiscImageMediaType.noteDiscImage(url); return }
            EngineLog.emitLazy("[Demuxer] AE#860: no disc structure behind hint; opening as ordinary media", category: .demux)
            try openHTTPStream(url: url, extraHeaders: extraHeaders, isLive: isLive, routesDiscMediaType: false)
        }
    }
    private func openHTTPDiscImage(url: URL, extraHeaders: [String: String], selectTitleID: Int?, selectPlaylist: String?) throws -> Bool {
        let warm = HTTPDiscIOReader.takePrewarm(for: url, extraHeaders: extraHeaders)
        func restorePrewarm() { if let warm { SourcePrewarmStore.shared.store(warm, for: url) } }
        let openHandle = HTTPDiscIOReader.OpenHandle()
        providerLock.withLock { pendingDiscOpen = openHandle }
        defer { providerLock.withLock { pendingDiscOpen = nil } }
        if isCloseRequested { restorePrewarm(); throw DemuxerError.openFailed(code: -1) }
        let opened: HTTPDiscIOReader?
        do { opened = try HTTPDiscIOReader.open(url: url, extraHeaders: extraHeaders, prewarmed: warm, handle: openHandle) }
        catch { if isCloseRequested { restorePrewarm() }; throw error }
        if opened == nil, isCloseRequested { restorePrewarm(); throw DemuxerError.openFailed(code: -1) }
        if let discReader = opened {
            adoptOwnedSourceReader(discReader)
            if isCloseRequested { releaseOwnedSourceReader(); throw DemuxerError.openFailed(code: -1) }
            let discInfo: DiscInfo?
            do { discInfo = try DiscReader.wrap(discReader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: url.absoluteString) }
            catch { releaseOwnedSourceReader(); restorePrewarm(); throw error }
            if let discInfo { try openDiscBridge(discInfo, stream: discInfo.reader, isLive: false, ownsStream: true); return true }
            releaseOwnedSourceReader()
        }
        restorePrewarm(); return false
    }
    private func openHTTPStream(url: URL, extraHeaders: [String: String], isLive: Bool, routesDiscMediaType: Bool) throws {
        let reader = AVIOReader(
            url: url, extraHeaders: extraHeaders, label: openProfile.readerLabel,
            chunkSize: openProfile.avioChunkSize, prefetchEnabled: openProfile.avioPrefetch, isLive: isLive,
            chunkRequestTimeout: openProfile.avioRequestTimeout, chunkMaxRetries: openProfile.avioMaxRetries,
            boundedInitialFetch: openProfile.boundedInitialFetch, sequentialOnly: openProfile.avioSequentialOnly,
            detourBlockCap: openProfile.avioDetourBlockCap, heldConnection: openProfile.avioHeldConnection,
            sourceOpenPolicy: openProfile.sourceOpenPolicy, requestHeaderStore: openProfile.requestHeaders,
            diagnosticContext: openProfile.diagnosticContext, routesDiscMediaType: routesDiscMediaType,
            prefetchesTrailingIndex: openProfile.avioPrefetchesTrailingIndex,
            tailPrefetchBytes: openProfile.avioTailPrefetchBytes, sourceIdentity: openProfile.avioSourceIdentity,
            liveReopenURL: isLive ? openProfile.liveReopenURL : nil)
        reader.onNetworkPhaseChanged = onNetworkPhaseChanged; reader.playIntentProvider = playIntentProvider
        do { try openWithProvider(reader, isLive: isLive) }
        catch AVIOReaderError.dashManifest { try openDASH(manifestURL: url, extraHeaders: extraHeaders) }
    }
    private func openDASH(manifestURL url: URL, extraHeaders: [String: String]) throws {
        let opener = DASHSourceOpener(manifestURL: url, headers: extraHeaders,
                                      requestTimeout: max(openProfile.avioRequestTimeout, 10), fetchesAhead: openProfile.avioPrefetch)
        providerLock.withLock { pendingDASHOpener = opener }
        defer { providerLock.withLock { pendingDASHOpener = nil } }
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        let reader = try opener.open()
        adoptOwnedSourceReader(reader)
        if isCloseRequested { releaseOwnedSourceReader(); throw DemuxerError.openFailed(code: -1) }
        auditSource = nil
        do { try openWithProvider(CustomIOReaderBridge(reader: reader), inputFormat: av_find_input_format("mp4"), isLive: false) }
        catch { releaseOwnedSourceReader(); throw error }
    }
    private func abandonProvider(_ provider: AVIOProvider) { provider.markClosed(); provider.close(); avioProvider = nil }
    private func openWithProvider(_ provider: AVIOProvider, inputFormat: UnsafePointer<AVInputFormat>? = nil, isLive: Bool = false) throws {
        if closeRequestLock.withLock({ if !closeRequested { avioProvider = provider }; return closeRequested }) {
            throw DemuxerError.openFailed(code: -1)
        }
        do { try provider.open() } catch {
            openTransportFailureCode = (provider as? AVIOReader)?.lastTransportFailureCode
            abandonProvider(provider); throw error
        }
        if isCloseRequested { abandonProvider(provider); throw DemuxerError.openFailed(code: -1) }
        reportOpenStage(.sourceOpened)
        alignLiveReopenIfNeeded(provider, isLive: isLive)
        guard let ctx = avformat_alloc_context() else { avioProvider?.close(); avioProvider = nil; throw DemuxerError.openFailed(code: -1) }
        ctx.pointee.pb = provider.context; applyProbeBudget(ctx); formatContext = ctx
        probeFragmentedRandomAccess(provider: provider, isLive: isLive)
        var ctxPtr: UnsafeMutablePointer<AVFormatContext>? = ctx, opts: OpaquePointer? = nil
        Self.applyDemuxerOptions(&opts, isLive: isLive, skipDurationEstimate: openProfile.avioSequentialOnly,
                                 skipAttachments: openProfile.skipsAttachments, decryption: openProfile.decryption)
        if fragmentRandomAccess != nil { av_dict_set(&opts, "lazy_frag_index", "1", 0) }
        let resolvedFormat = inputFormat ?? ((isLive && (provider as? AVIOReader)?.openedLiveMPEGTSPrefix == true) ? av_find_input_format("mpegts") : nil)
        let ret = avformat_open_input(&ctxPtr, nil, resolvedFormat, &opts)
        av_dict_free(&opts)
        guard ret == 0, let openedCtx = ctxPtr else {
            formatContext = nil; openTransportFailureCode = (avioProvider as? AVIOReader)?.lastTransportFailureCode
            avioProvider?.close(); avioProvider = nil; throw DemuxerError.openFailed(code: ret)
        }
        formatContext = openedCtx; reportOpenStage(.containerOpened)
        try finishOpen(openedCtx, isProviderBacked: true)
    }
    private func alignLiveReopenIfNeeded(_ provider: AVIOProvider, isLive: Bool) {
        switch LiveReopenAlignment.decision(isLive: isLive, isSeekable: provider.isSeekable,
                                            sourceSurvivesReopen: provider.sourceSurvivesReopen, currentSourceOffset: provider.currentSourceOffset) {
        case .alignTo(let offset):
            let landed = avio_seek(provider.context, offset, SEEK_SET)
            switch LiveReopenAlignment.verify(requestedOffset: offset, avioLanded: landed, readerReportsAfter: provider.currentSourceOffset) {
            case .aligned: EngineLog.emitLazy("[Demuxer] live reopen aligned to cursor at \(offset) bytes", category: .demux)
            case .seekRefused(let l): EngineLog.emitLazy("[Demuxer] live reopen could not align to \(offset) bytes (avio_seek -> \(l))", category: .demux)
            case .readerMovedUnderAlignment(let after):
                EngineLog.emitLazy("[Demuxer] live reopen aligned axis to \(offset) bytes, but reader then reported \(after) (axis mismatch; see docs/formats.md)", category: .demux)
            }
        case .cannotAlignReaderSilentOnPosition:
            EngineLog.emitLazy("[Demuxer] live reopen: retained reader silent on position; reading from base", category: .demux)
        case .readFromCurrentPosition: break
        }
    }
    private func probeFragmentedRandomAccess(provider: AVIOProvider, isLive: Bool) {
        fragmentRandomAccess = nil
        guard Self.lazyFragmentIndexAvailable, let reader = provider as? AVIOReader, let pb = provider.context,
              !isLive, provider.isSeekable, !openProfile.avioSequentialOnly, !Self.lazyFragmentIndexDisabled else { return }
        reader.setFragmentHeadersOnDemand(true)
        let started = DispatchTime.now(), headers = openProfile.requestHeaders?.current ?? openRequestHeaders, timeout = min(openProfile.avioRequestTimeout, 10)
        let probe = FragmentedMP4RandomAccess.probe(pb) { [weak self, weak reader] offsets, fileSize in
            guard let reader else { return [:] }
            return FragmentedMP4RandomAccess.prefetchMoofs(
                url: reader.url, headers: headers, fileSize: fileSize, offsets: offsets, timeout: timeout,
                shouldAbort: { [weak self, weak reader] in (self?.isCloseRequested ?? true) || (reader?.isClosed ?? true) },
                onBytes: { [weak reader] n in reader?.addBytesFetched(n) })
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        switch probe {
        case .usable(let access):
            fragmentRandomAccess = access
            EngineLog.emitLazy("[Demuxer] fragmented MP4: mfra lists \(access.times.count) video SAPs over \(String(format: "%.1f", access.startsSeconds.last ?? 0)) s (read in \(String(format: "%.0f", ms)) ms); indexing lazily", category: .demux)
        case .unusable(let reason):
            reader.setFragmentHeadersOnDemand(false)
            EngineLog.emitLazy("[Demuxer] fragmented MP4, indexed in full: \(reason)", category: .demux)
        case .notFragmented:
            reader.setFragmentHeadersOnDemand(false)
        }
    }
    private func finishOpen(_ ctx: UnsafeMutablePointer<AVFormatContext>, isProviderBacked: Bool) throws {
        do {
            if isProviderBacked { declareDiscSubpictureStreams(ctx) }
            try probeStreams(ctx); try refuseEncryptedSamplesWithoutKey(ctx); try refuseKeysThatDoNotDecrypt(ctx)
        } catch {
            var closingCtx: UnsafeMutablePointer<AVFormatContext>? = isProviderBacked ? formatContext : ctx
            if closingCtx != nil { avformat_close_input(&closingCtx) }
            formatContext = nil
            if isProviderBacked {
                openTransportFailureCode = (avioProvider as? AVIOReader)?.lastTransportFailureCode
                avioProvider?.close(); avioProvider = nil; releaseOwnedSourceReader()
            }
            onResourceTeardownForTesting?(Thread.isMainThread); throw error
        }
        accessLock.withLock { refreshStreamTableLocked(rebuildTracks: true) }
        reportOpenStage(.streamsProbed)
        if isProviderBacked { avioProvider?.markOpenPhaseFinished() }
        promoteAlternativeTransferHLG(); applyUntaggedVideoColor(); applyStandardDefinitionColor()
    }
    func beginIndexPass() { avioProvider?.beginIndexPass() }
    func endIndexPass() { avioProvider?.endIndexPass() }
    func notePlaybackRepositioned() { avioProvider?.notePlaybackRepositioned() }
    private func applyProbeBudget(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        ctx.pointee.probesize = openProfile.probesize; ctx.pointee.max_analyze_duration = openProfile.maxAnalyzeDuration
        if let fps = openProfile.fpsProbeSize { ctx.pointee.fps_probe_size = fps }
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in opaque.map { Unmanaged<DemuxInterrupt>.fromOpaque($0).takeUnretainedValue().shouldInterrupt() ? 1 : 0 } ?? 0 },
            opaque: Unmanaged.passUnretained(interrupt).toOpaque())
    }
    static let declaredDiscTitleProbesize: Int64 = 8 * 1024 * 1024
    static let declaredDiscTitleMaxAnalyzeDuration: Int64 = 5 * 1_000_000
    private func declareDiscSubpictureStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard let ids = discSubpictureStreamIDs, !ids.isEmpty,
              let name = ctx.pointee.iformat?.pointee.name, String(cString: name) == "mpeg" else { return }
        let existing = Set((0..<Int(ctx.pointee.nb_streams)).compactMap { ctx.pointee.streams[$0]?.pointee.id })
        var declared = 0
        for id in ids where !existing.contains(Int32(id)) {
            guard let stream = avformat_new_stream(ctx, nil), let par = stream.pointee.codecpar else { break }
            stream.pointee.id = Int32(id); subpictureAssemblers[stream.pointee.index] = DVDSubpictureAssembler()
            stream.pointee.time_base = AVRational(num: 1, den: 90000); stream.pointee.pts_wrap_bits = 64
            par.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE; par.pointee.codec_id = AV_CODEC_ID_DVD_SUBTITLE
            declared += 1
        }
        if declared > 0 { EngineLog.emitLazy("[Demuxer] declared \(declared) DVD subpicture stream(s) from the IFO (#651)", category: .demux) }
    }
    private func boundProbeForDeclaredDiscTitle(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard discSubpictureStreamIDs != nil, let name = ctx.pointee.iformat?.pointee.name, String(cString: name) == "mpeg" else { return }
        ctx.pointee.probesize = min(ctx.pointee.probesize, Self.declaredDiscTitleProbesize)
        ctx.pointee.max_analyze_duration = min(ctx.pointee.max_analyze_duration, Self.declaredDiscTitleMaxAnalyzeDuration)
    }
    private static func applyDemuxerOptions(
        _ opts: inout OpaquePointer?, isLive: Bool = false, skipDurationEstimate: Bool = false,
        skipAttachments: Bool = false, decryption: ClearKeyDecryption? = nil
    ) {
        av_dict_set(&opts, "fflags", "+genpts", 0)
        if let d = decryption {
            func hex(_ b: Data) -> String { b.map { String(format: "%02x", $0) }.joined() }
            if let key = d.defaultKey { av_dict_set(&opts, "decryption_key", hex(key), 0) }
            if !d.keysByKeyID.isEmpty {
                av_dict_set(&opts, "decryption_keys", d.keysByKeyID.map { "\(hex($0.key))=\(hex($0.value))" }.joined(separator: ":"), 0)
            }
        }
        if skipAttachments { av_dict_set(&opts, "skip_attachments", "1", 0) }
        if isLive || skipDurationEstimate { av_dict_set(&opts, "skip_estimate_duration_from_pts", "1", 0) }
    }
    static func isAttachedPicture(disposition: Int32) -> Bool { (disposition & AV_DISPOSITION_ATTACHED_PIC) != 0 }
    private func reclassifyAttachedPictures(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        var count = 0
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar,
                  Self.isAttachedPicture(disposition: s.pointee.disposition) else { continue }
            par.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT; count += 1
        }
        attachedPictureStreamsReclassified = count
    }
    private func probeStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        unresolvableAudioStreams = []; unnamedAttachmentsParked = 0
        guard !openProfile.skipStreamInfo else { logStreams(ctx); return }
        reclassifyAttachedPictures(ctx); boundProbeForDeclaredDiscTitle(ctx)
        let parkedAudio = parkUnresolvableAudio(ctx), parkedSubs = parkSparseSubtitles(ctx)
        let parkedData = parkUnnamedDataStreams(ctx), parkedAttachments = parkUnnamedAttachments(ctx)
        let bytesBefore = ctx.pointee.pb?.pointee.bytes_read ?? 0, callStart = DispatchTime.now().uptimeNanoseconds
        interrupt.armHeaderWait(ctx, startedAt: callStart)
        let findRet = avformat_find_stream_info(ctx, nil)
        let headerWaitReleasedAfter = interrupt.disarmHeaderWait(), callReturn = DispatchTime.now().uptimeNanoseconds
        restoreCodecType(ctx, parkedAudio, to: AVMEDIA_TYPE_AUDIO); restoreCodecType(ctx, parkedSubs, to: AVMEDIA_TYPE_SUBTITLE)
        keepsUnnamedDataDiscarded = Demuxer.isMPEGTS(ctx)
        if !keepsUnnamedDataDiscarded { for (i, d) in parkedData where i < Int(ctx.pointee.nb_streams) { ctx.pointee.streams[i]?.pointee.discard = d } }
        for i in parkedAttachments where i < Int(ctx.pointee.nb_streams) { ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_id = AV_CODEC_ID_NONE }
        probeReport = makeProbeReport(ctx, parkedAudio: parkedAudio, bytesBefore: bytesBefore, callStart: callStart,
                                      callReturn: callReturn, headerWaitReleasedAfter: headerWaitReleasedAfter,
                                      attachmentsParked: parkedAttachments.count)
        guard findRet >= 0 else { emitOpenTimings(outcome: "find_stream_info failed (\(findRet))"); throw DemuxerError.streamInfoFailed(code: findRet) }
        logStreams(ctx); armBluRayDolbyVisionLayers(ctx)
        if dvdCellFold, clipBase0Sec.isNaN, ctx.pointee.start_time != Int64.min {
            clipBase0Sec = Double(ctx.pointee.start_time) / Double(AV_TIME_BASE)
        }
        armGeneratedPTSSuppression(ctx)
        if openProfile.auditsRecordlessDolbyVision, let source = auditSource {
            let idx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            if idx >= 0, let par = ctx.pointee.streams[Int(idx)]?.pointee.codecpar {
                DolbyVisionRecordAudit.addRecordIfProfile5(codecpar: par, url: source.url, extraHeaders: source.headers, decryption: openProfile.decryption)
            }
        }
    }
    private func makeProbeReport(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, parkedAudio: [Int], bytesBefore: Int64,
        callStart: UInt64, callReturn: UInt64, headerWaitReleasedAfter: UInt64?, attachmentsParked: Int
    ) -> ProbeReport {
        let isTS = Demuxer.isMPEGTS(ctx)
        var programs = 0, pmtMissing = 0, unresolved = 0
        for i in 0..<Int(ctx.pointee.nb_programs) {
            guard let p = ctx.pointee.programs[i] else { continue }
            programs += 1; if isTS, p.pointee.pmt_version == -1 { pmtMissing += 1 }
        }
        for i in 0..<Int(ctx.pointee.nb_streams) where !parkedAudio.contains(i) {
            guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar,
                  !Self.isAttachedPicture(disposition: s.pointee.disposition) else { continue }
            let p = par.pointee
            if ProbeReport.isUnresolved(codecType: p.codec_type, width: p.width, format: p.format,
                                        hasDecoder: avcodec_find_decoder(p.codec_id) != nil,
                                        sampleRate: p.sample_rate, channels: p.ch_layout.nb_channels) { unresolved += 1 }
        }
        let pb = ctx.pointee.pb?.pointee, bytes = max(0, (pb?.bytes_read ?? bytesBefore) - bytesBefore)
        let closedAt = interrupt.closeRequestedAt.flatMap { $0 <= callReturn ? $0 : nil }
        let stop = ProbeReport.stop(
            closeRequested: closedAt != nil,
            interrupted: probeControl?.isStopped == true || interrupt.inputCeilingHit || (avioProvider?.readByteBudgetExhausted ?? false),
            readError: (pb?.error ?? 0) != 0, eofReached: (pb?.eof_reached ?? 0) != 0,
            noHeader: (ctx.pointee.ctx_flags & AVFMTCTX_NOHEADER) != 0,
            unresolved: unresolved, probeBytes: bytes, probesize: ctx.pointee.probesize)
        return ProbeReport(stop: stop, unresolved: unresolved, programs: programs, pmtMissing: pmtMissing,
                           headerWaitReleasedAfter: headerWaitReleasedAfter, probeBytes: bytes,
                           closeToReturn: closedAt.map { callReturn - max($0, callStart) }, attachmentsParked: attachmentsParked)
    }

    // MARK: - Probe Stream Parking

    struct UnresolvableAudioStream: Equatable, Sendable { let index: Int; let codec: String }
    private(set) var unresolvableAudioStreams: [UnresolvableAudioStream] = []
    static func audioCannotResolve(codecID: AVCodecID, codecType: AVMediaType, sampleRate: Int32, channels: Int32) -> Bool {
        codecType == AVMEDIA_TYPE_AUDIO && codecID != AV_CODEC_ID_NONE && (sampleRate == 0 || channels == 0) && avcodec_find_decoder(codecID) == nil
    }

    /// Parks PGS always, plus DVB/DVD/WebVTT when params are missing so they don't burn the 50 MiB / 60 s probe budget.
    static func sparseSubtitleNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType, width: Int32, extradataSize: Int32) -> Bool {
        guard codecType == AVMEDIA_TYPE_SUBTITLE else { return false }
        switch codecID {
        case AV_CODEC_ID_HDMV_PGS_SUBTITLE: return true
        case AV_CODEC_ID_DVB_SUBTITLE, AV_CODEC_ID_DVD_SUBTITLE: return width == 0 && extradataSize == 0
        case AV_CODEC_ID_WEBVTT: return extradataSize == 0
        default: return false
        }
    }
    static func dataNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_DATA && codecID == AV_CODEC_ID_BIN_DATA
    }
    static func attachmentNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_ATTACHMENT && codecID == AV_CODEC_ID_NONE
    }
    private func parkUnresolvableAudio(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        var parked: [Int] = [], found: [UnresolvableAudioStream] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let par = ctx.pointee.streams[i]?.pointee.codecpar,
                  Self.audioCannotResolve(codecID: par.pointee.codec_id, codecType: par.pointee.codec_type,
                                          sampleRate: par.pointee.sample_rate, channels: par.pointee.ch_layout.nb_channels) else { continue }
            found.append(UnresolvableAudioStream(index: i, codec: String(cString: avcodec_get_name(par.pointee.codec_id))))
            par.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT; parked.append(i)
        }
        unresolvableAudioStreams = found
        if !found.isEmpty {
            EngineLog.emitLazy("[Demuxer] no decoder for audio stream(s) \(found.map { "\($0.index)=\($0.codec)" }.joined(separator: " ")); not probed", category: .demux)
        }
        return parked
    }
    private func parkSparseSubtitles(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        (0..<Int(ctx.pointee.nb_streams)).compactMap { i in
            guard let par = ctx.pointee.streams[i]?.pointee.codecpar,
                  Self.sparseSubtitleNeedsNoProbe(codecID: par.pointee.codec_id, codecType: par.pointee.codec_type,
                                                  width: par.pointee.width, extradataSize: par.pointee.extradata_size) else { return nil }
            par.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT; return i
        }
    }
    private func restoreCodecType(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ indices: [Int], to type: AVMediaType) {
        for i in indices where i < Int(ctx.pointee.nb_streams) { ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_type = type }
    }
    private func parkUnnamedDataStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>, from first: Int = 0) -> [(Int, AVDiscard)] {
        let count = Int(ctx.pointee.nb_streams)
        return (min(max(0, first), count)..<count).compactMap { i in
            guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar,
                  Self.dataNeedsNoProbe(codecID: par.pointee.codec_id, codecType: par.pointee.codec_type) else { return nil }
            let prev = s.pointee.discard; s.pointee.discard = AVDISCARD_ALL; return (i, prev)
        }
    }
    private func parkUnnamedAttachments(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        let parked = (0..<Int(ctx.pointee.nb_streams)).compactMap { i -> Int? in
            guard let par = ctx.pointee.streams[i]?.pointee.codecpar,
                  Self.attachmentNeedsNoProbe(codecID: par.pointee.codec_id, codecType: par.pointee.codec_type) else { return nil }
            par.pointee.codec_id = AV_CODEC_ID_BIN_DATA; return i
        }
        unnamedAttachmentsParked = parked.count; return parked
    }

    // MARK: - Split Dolby Vision Layers

    private func armBluRayDolbyVisionLayers(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        dropHeldDolbyVisionBaseLocked(); doviJoinsEnhancement = false
        doviLayers = SeparateDolbyVisionLayers.detect(ctx); foldsBluRayDolbyVisionLayers = doviLayers != nil
        guard let layers = doviLayers, let base = ctx.pointee.streams[Int(layers.base)],
              let enh = ctx.pointee.streams[Int(layers.enhancement)] else { return }
        doviBaseFraming = SeparateDolbyVisionLayers.framing(of: base)
        doviEnhancementFraming = SeparateDolbyVisionLayers.framing(of: enh)
        doviEnhancementParameterSets = SeparateDolbyVisionLayers.parameterSets(of: enh)
        let declared = SeparateDolbyVisionLayers.declareSingleTrackProfile7(base)
        let tag = layers.carriage == .transportPID ? "Blu-ray Dolby Vision (PID 0x1011/0x1015)" : "Dolby Vision dual track"
        EngineLog.emitLazy("[Demuxer] \(tag): base=\(layers.base) enh=\(layers.enhancement); RPUs folded, \(declared ? "declared Profile 7" : "record kept")", category: .demux)
    }
    @discardableResult
    func enableDolbyVisionEnhancementLayerJoin() -> Bool {
        accessLock.withLock {
            guard let layers = doviLayers, let ctx = formatContext,
                  let par = ctx.pointee.streams[Int(layers.base)]?.pointee.codecpar else { return false }
            if doviJoinsEnhancement { return true }
            guard SeparateDolbyVisionLayers.canJoin(baseFraming: doviBaseFraming) else {
                EngineLog.emitLazy("[Demuxer] Dolby Vision: enhancement layer not joined (base framing \(doviBaseFraming))", category: .demux)
                return false
            }
            var original: [UInt8]?
            if doviBaseFraming == .annexB {
                guard let ed = par.pointee.extradata, par.pointee.extradata_size > 0 else { return false }
                let bytes = [UInt8](UnsafeBufferPointer(start: ed, count: Int(par.pointee.extradata_size)))
                guard let record = VideoConfigRecord.fromAnnexB(
                        VideoConfigRecord.canonicalizeAnnexBHEVCConfigRecord(bytes) ?? bytes,
                        codecID: par.pointee.codec_id, width: par.pointee.width, height: par.pointee.height),
                      Self.replaceExtradata(of: par, with: record) else { return false }
                original = bytes
            }
            dropHeldDolbyVisionBaseLocked(); doviJoinsEnhancement = true; doviOriginalBaseExtradata = original
            EngineLog.emitLazy("[Demuxer] Dolby Vision: enhancement stream=\(layers.enhancement) joined into base (\(layers.carriage == .transportPID ? "transport PID" : "track"))", category: .demux)
            return true
        }
    }
    func disableDolbyVisionEnhancementLayerJoin() {
        accessLock.withLock {
            guard doviJoinsEnhancement else { return }
            dropHeldDolbyVisionBaseLocked(); doviJoinsEnhancement = false
            if let orig = doviOriginalBaseExtradata, let layers = doviLayers, let par = formatContext?.pointee.streams[Int(layers.base)]?.pointee.codecpar {
                _ = Self.replaceExtradata(of: par, with: orig)
            }
            doviOriginalBaseExtradata = nil
        }
    }
    static func replaceExtradata(of par: UnsafeMutablePointer<AVCodecParameters>, with bytes: [UInt8]) -> Bool {
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let buf = av_malloc(bytes.count + pad) else { return false }
        let typed = buf.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { if let b = $0.baseAddress { memcpy(typed, b, bytes.count) } }
        memset(typed + bytes.count, 0, pad); av_freep(&par.pointee.extradata)
        par.pointee.extradata = typed; par.pointee.extradata_size = Int32(bytes.count)
        return true
    }
    private func dropHeldDolbyVisionBaseLocked() {
        for held in doviPairing.drain() + doviJoin.reset() { var p: UnsafeMutablePointer<AVPacket>? = held; trackedPacketFree(&p) }
        doviJoinNeedsParameterSets = true
    }
    private func releaseDolbyVisionBaseLocked(atEnd: Bool = false) -> UnsafeMutablePointer<AVPacket>? {
        if doviJoinsEnhancement {
            while true {
                for r in doviJoin.takeRetired() { var p: UnsafeMutablePointer<AVPacket>? = r; trackedPacketFree(&p) }
                guard let step = doviJoin.next(atEnd: atEnd) else { return nil }
                switch step {
                case .discard(let u): var p: UnsafeMutablePointer<AVPacket>? = u; trackedPacketFree(&p)
                case let .pair(base, enh):
                    if enh == nil { noteUnpairedBase() }
                    if let joined = composeJoinedLocked(base: base, enhancement: enh) { return joined }
                }
            }
        }
        guard let out = doviPairing.release(atEnd: atEnd) else { return nil }
        if !out.paired { noteUnpairedBase() }
        return out.unit
    }
    private func composeJoinedLocked(base: UnsafeMutablePointer<AVPacket>, enhancement: UnsafeMutablePointer<AVPacket>?) -> UnsafeMutablePointer<AVPacket>? {
        var baseOwned: UnsafeMutablePointer<AVPacket>? = base, enhOwned: UnsafeMutablePointer<AVPacket>? = enhancement
        defer { trackedPacketFree(&baseOwned); trackedPacketFree(&enhOwned) }
        let enhBuf = enhancement.map { UnsafeRawBufferPointer(start: $0.pointee.data, count: Int(max(0, $0.pointee.size))) }
        let bytes = DolbyVisionLayerUnits.compose(
            base: UnsafeRawBufferPointer(start: base.pointee.data, count: Int(max(0, base.pointee.size))), baseFraming: doviBaseFraming,
            enhancement: enhBuf, enhancementFraming: doviEnhancementFraming, parameterSets: doviEnhancementParameterSets,
            injectParameterSets: doviJoinNeedsParameterSets || (enhBuf.map { DolbyVisionLayerUnits.isIRAP($0, framing: doviEnhancementFraming) } ?? false))
        if enhancement != nil { doviJoinNeedsParameterSets = false }
        guard let size = Int32(exactly: bytes.count), size > 0, let joined = trackedPacketAlloc() else { return nil }
        var out: UnsafeMutablePointer<AVPacket>? = joined
        guard av_new_packet(joined, size) >= 0, av_packet_copy_props(joined, base) >= 0 else { trackedPacketFree(&out); return nil }
        bytes.withUnsafeBufferPointer { _ = memcpy(joined.pointee.data, $0.baseAddress!, bytes.count) }
        joined.pointee.stream_index = base.pointee.stream_index
        return joined
    }
    private func foldDolbyVisionLayersLocked(_ read: UnsafeMutablePointer<AVPacket>, _ layers: SeparateDolbyVisionLayers) -> UnsafeMutablePointer<AVPacket>? {
        if doviJoinsEnhancement {
            let isBase = read.pointee.stream_index == layers.base
            guard isBase || read.pointee.stream_index == layers.enhancement else { return read }
            guard let ctx = formatContext, ctx.pointee.streams[Int(read.pointee.stream_index)] != nil else {
                var p: UnsafeMutablePointer<AVPacket>? = read; trackedPacketFree(&p); return nil
            }
            let irap = DolbyVisionLayerUnits.isIRAP(UnsafeRawBufferPointer(start: read.pointee.data, count: Int(max(0, read.pointee.size))),
                                                    framing: isBase ? doviBaseFraming : doviEnhancementFraming)
            let entry = DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>.Entry(unit: read, pts: layerMicros(of: read), isIRAP: irap)
            if isBase { doviJoin.addBase(entry) } else { doviJoin.addEnhancement(entry) }
            return nil
        }
        let baseFraming = doviBaseFraming
        switch read.pointee.stream_index {
        case layers.enhancement:
            var pkt: UnsafeMutablePointer<AVPacket>? = read; defer { trackedPacketFree(&pkt) }
            guard let rpu = DolbyVisionLayerUnits.rpu(in: UnsafeRawBufferPointer(start: read.pointee.data, count: Int(max(0, read.pointee.size))),
                                                      framing: doviEnhancementFraming) else { return nil }
            doviPairing.addRPU(rpu, pts: layerMicros(of: read)) { DolbyVisionLayerUnits.append($1, to: $0, framing: baseFraming) }
            return nil
        case layers.base:
            doviPairing.addBase(read, pts: layerMicros(of: read)) { DolbyVisionLayerUnits.append($1, to: $0, framing: baseFraming) }
            return nil
        default: return read
        }
    }
    private func layerMicros(of pkt: UnsafeMutablePointer<AVPacket>) -> Int64 {
        let stamp = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
        guard stamp != Int64.min, let ctx = formatContext, pkt.pointee.stream_index >= 0,
              pkt.pointee.stream_index < Int32(ctx.pointee.nb_streams),
              let st = ctx.pointee.streams[Int(pkt.pointee.stream_index)] else { return Int64.min }
        return av_rescale_q(stamp, st.pointee.time_base, AVRational(num: 1, den: 1_000_000))
    }
    private func noteUnpairedBase() {
        doviUnpairedBase += 1
        if doviUnpairedBase == 1 || doviUnpairedBase % 500 == 0 {
            EngineLog.emitLazy("[Demuxer] Blu-ray Dolby Vision: \(doviUnpairedBase) base picture(s) without RPU", category: .demux)
        }
    }

    // MARK: - VFW PTS Repair, Encryption & Color Post-Open Checks

    private func armGeneratedPTSSuppression(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        generatedPTSStreams.removeAll()
        streamTableLock.withLock { aviMPEG4CacheTimingStreams.removeAll() }
        guard let nameC = ctx.pointee.iformat?.pointee.name else { return }
        let formatName = String(cString: nameC)
        guard VFWDecodeOrderPTSRepair.containerWithholdsPTS(formatName) else { return }
        for index in 0..<Int32(ctx.pointee.nb_streams) {
            guard let par = ctx.pointee.streams[Int(index)]?.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_VIDEO else { continue }
            let shape = VFWDecodeOrderPTSRepair.StreamShape(codecTag: par.pointee.codec_tag, videoDelay: par.pointee.video_delay, codecID: par.pointee.codec_id)
            guard VFWDecodeOrderPTSRepair.suppressesGeneratedPTS(formatName: formatName, shape: shape) else { continue }
            generatedPTSStreams.insert(index)
            if formatName.split(separator: ",").contains("avi"), shape.codecID == AV_CODEC_ID_MPEG4 {
                streamTableLock.withLock { _ = aviMPEG4CacheTimingStreams.insert(index) }
            }
            EngineLog.emitLazy("[Demuxer] AE#407 stream=\(index) in \(formatName) (tag=\(fourCC(par.pointee.codec_tag)) delay=\(par.pointee.video_delay)): clearing +genpts PTS", category: .demux)
        }
    }
    private func fourCC(_ tag: UInt32) -> String {
        let text = String(decoding: [tag, tag >> 8, tag >> 16, tag >> 24].map { UInt8($0 & 0xFF) }, as: UTF8.self)
        return text.allSatisfy { $0.isASCII && !$0.isNewline && $0 != "\0" } ? text : String(format: "0x%08X", tag)
    }
    static let alternativeTransferVideoPacketBudget = 8, alternativeTransferPacketBudget = 64
    static let encryptionCheckPacketBudget = 64, keyCheckPacketBudget = 256
    private func encryptionCheckStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Set<Int32>? {
        guard !openProfile.skipStreamInfo, probeControl == nil,
              let name = ctx.pointee.iformat?.pointee.name, String(cString: name).split(separator: ",").contains("mov") else { return nil }
        let streams = Set((0..<Int(ctx.pointee.nb_streams)).compactMap { i -> Int32? in
            guard let s = ctx.pointee.streams[i], s.pointee.discard != AVDISCARD_ALL, let par = s.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO || par.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
                  !Self.isAttachedPicture(disposition: s.pointee.disposition) else { return nil }
            return Int32(i)
        })
        return streams.isEmpty ? nil : streams
    }
    private func refuseEncryptedOpen(_ error: DemuxerError, log line: String) -> DemuxerError {
        accessLock.withLock { dropPeekedPacketsLocked() }
        EngineLog.emitLazy("[Demuxer] AE#1180 " + line, category: .demux); return error
    }
    private func refuseEncryptedSamplesWithoutKey(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        guard openProfile.decryption == nil, var waiting = encryptionCheckStreams(ctx) else { return }
        do { try peekPackets(maxPackets: Self.encryptionCheckPacketBudget) { waiting.remove($0.pointee.stream_index); return waiting.isEmpty } }
        catch DemuxerError.encryptedWithoutKey {
            throw refuseEncryptedOpen(.encryptedWithoutKey, log: "source samples are CENC-encrypted without a decryption key")
        } catch {}
    }
    static func isMissingKeyID(code: Int32, ioError: Int32, decryption: ClearKeyDecryption?) -> Bool {
        code == -1 && ioError == 0 && (decryption.map { $0.defaultKey == nil && !$0.keysByKeyID.isEmpty } ?? false)
    }
    private func refuseKeysThatDoNotDecrypt(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        guard openProfile.decryption != nil, openProfile.checksDecryptionKey, let streams = encryptionCheckStreams(ctx) else { return }
        var samples: [Int32: [UnsafeMutablePointer<AVPacket>]] = Dictionary(uniqueKeysWithValues: streams.map { ($0, []) })
        defer { for pkts in samples.values { for p in pkts { var o: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&o) } } }
        let wanted = DecryptionKeyCheck.samplesPerStream
        do {
            try peekPackets(maxPackets: Self.keyCheckPacketBudget) { pkt in
                let i = pkt.pointee.stream_index
                if let taken = samples[i], taken.count < wanted, !taken.isEmpty || (pkt.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                   let copy = av_packet_clone(pkt) { samples[i]?.append(copy) }
                return samples.values.allSatisfy { $0.count >= wanted }
            }
        } catch DemuxerError.decryptionFailed {
            throw refuseEncryptedOpen(.decryptionFailed, log: "sample key ID has no matching key in LoadOptions.decryption")
        } catch {}
        var refusals: [String] = [], videoRefused = false, anyDecrypts = false
        for (i, pkts) in samples.sorted(by: { $0.key < $1.key }) {
            guard let par = ctx.pointee.streams[Int(i)]?.pointee.codecpar else { continue }
            switch DecryptionKeyCheck.verdict(codecpar: par, packets: pkts) {
            case .decrypts: anyDecrypts = true
            case .wrongKey(let f): refusals.append("stream \(i) \(f)/\(pkts.count)"); if par.pointee.codec_type == AVMEDIA_TYPE_VIDEO { videoRefused = true }
            case .inconclusive: continue
            }
        }
        guard !refusals.isEmpty, videoRefused || !anyDecrypts else { return }
        throw refuseEncryptedOpen(.decryptionFailed, log: "decrypted samples do not decode (\(refusals.joined(separator: ", ")))")
    }
    private func promoteAlternativeTransferHLG() {
        guard !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        typealias Gate = (declared: AVColorTransferCharacteristic, codec: A53SEIParser.CodecKind, framing: A53SEIParser.NALFraming)
        guard let gate = withStream(at: index, { s -> Gate? in
            guard s.pointee.discard != AVDISCARD_ALL, let par = s.pointee.codecpar,
                  AlternativeTransferSEI.declaredTransferMayHideHLG(
                    codecID: par.pointee.codec_id, primaries: par.pointee.color_primaries, transfer: par.pointee.color_trc) else { return nil }
            let codec: A53SEIParser.CodecKind = par.pointee.codec_id == AV_CODEC_ID_HEVC ? .hevc : .h264
            return (par.pointee.color_trc, codec, A53SEIParser.nalFraming(codec: codec, extradata: par.pointee.extradata, size: Int(par.pointee.extradata_size)))
        }) ?? nil else { return }
        var videoPackets = 0, preferred: UInt8?
        try? peekPackets(maxPackets: Self.alternativeTransferPacketBudget) { pkt in
            guard pkt.pointee.stream_index == index, let data = pkt.pointee.data else { return false }
            videoPackets += 1
            preferred = AlternativeTransferSEI.preferredTransfer(in: data, size: Int(pkt.pointee.size), codec: gate.codec, framing: gate.framing)
            return preferred != nil || videoPackets >= Self.alternativeTransferVideoPacketBudget
        }
        guard preferred == AlternativeTransferSEI.hlgTransfer,
              withStream(at: index, { $0.pointee.codecpar?.pointee.color_trc = AVCOL_TRC_ARIB_STD_B67 }) != nil else { return }
        let name = av_color_transfer_name(gate.declared).map { String(cString: $0) } ?? "\(gate.declared.rawValue)"
        EngineLog.emitLazy("[Demuxer] AE#839 stream=\(index): alternative transfer SEI names HLG over declared trc=\(name) (videoPackets=\(videoPackets))", category: .demux)
    }
    private func applyUntaggedVideoColor() {
        let assumption = openProfile.untaggedVideoColor
        guard assumption != .standard, !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        typealias Reading = (candidate: ColorDescription?, declared: ColorDescription, depth: Int, hasRecord: Bool, hevcFraming: VideoNALFraming?)
        guard let reading = withStream(at: index, { s -> Reading? in
            guard s.pointee.discard != AVDISCARD_ALL, let par = s.pointee.codecpar else { return nil }
            let declared = ColorDescription(codecpar: par), hasRecord = AetherEngine.dvConfig(stream: s) != nil
            let depth = ColorDescription.bitDepth(pixelFormat: par.pointee.format, bitsPerRawSample: par.pointee.bits_per_raw_sample)
            let framing = par.pointee.codec_id == AV_CODEC_ID_HEVC
                ? A53SEIParser.nalFraming(codec: .hevc, extradata: par.pointee.extradata, size: Int(par.pointee.extradata_size)) : nil
            return (ColorDescription.assumed(assumption, for: declared, bitDepth: depth, isDolbyVision: hasRecord), declared, depth, hasRecord, framing)
        }) ?? nil else { return }
        let name = assumption == .hdr10 ? "hdr10" : "hlg"
        guard let applied = reading.candidate else {
            let d = reading.declared
            let lbl: (UnsafePointer<CChar>?, Int32) -> String = { $0.map { String(cString: $0) } ?? "\($1)" }
            let reason = reading.hasRecord ? "stream is Dolby Vision"
                : (d.primaries != AVCOL_PRI_UNSPECIFIED || d.transfer != AVCOL_TRC_UNSPECIFIED || d.matrix != AVCOL_SPC_UNSPECIFIED)
                    ? "declares primaries=\(lbl(av_color_primaries_name(d.primaries), Int32(d.primaries.rawValue))) trc=\(lbl(av_color_transfer_name(d.transfer), Int32(d.transfer.rawValue))) matrix=\(lbl(av_color_space_name(d.matrix), Int32(d.matrix.rawValue)))"
                    : (reading.depth > 0 ? "stream is \(reading.depth)-bit" : "bit depth is unknown")
            EngineLog.emitLazy("[Demuxer] AE#1103 stream=\(index): untaggedVideoColor=\(name) not applied, \(reason)",
                           category: .demux, level: reading.hasRecord ? .info : .verbose)
            return
        }
        if let framing = reading.hevcFraming, firstVideoPacketsCarryRPU(index: index, framing: framing) {
            EngineLog.emitLazy("[Demuxer] AE#1103 stream=\(index): untaggedVideoColor=\(name) skipped, carries recordless Dolby Vision RPU", category: .demux); return
        }
        _ = withStream(at: index) { s in
            guard let par = s.pointee.codecpar else { return }
            par.pointee.color_primaries = applied.primaries; par.pointee.color_trc = applied.transfer
            par.pointee.color_space = applied.matrix; par.pointee.color_range = applied.range
        }
        EngineLog.emitLazy("[Demuxer] AE#1103 stream=\(index): untagged \(reading.depth)-bit video shown as \(name)", category: .demux)
    }
    private func applyStandardDefinitionColor() {
        guard !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        guard let cand = withStream(at: index, { s -> (guess: ColorDescription, hevcFraming: VideoNALFraming?)? in
            guard s.pointee.discard != AVDISCARD_ALL, let par = s.pointee.codecpar,
                  !Self.isRGBPixelFormat(par.pointee.format), AetherEngine.dvConfig(stream: s) == nil,
                  let guess = ColorDescription.standardDefinitionGuess(for: ColorDescription(codecpar: par), width: par.pointee.width, height: par.pointee.height) else { return nil }
            let depth = ColorDescription.bitDepth(pixelFormat: par.pointee.format, bitsPerRawSample: par.pointee.bits_per_raw_sample)
            let framing = par.pointee.codec_id == AV_CODEC_ID_HEVC && depth >= 10
                ? A53SEIParser.nalFraming(codec: .hevc, extradata: par.pointee.extradata, size: Int(par.pointee.extradata_size)) : nil
            return (guess, framing)
        }) ?? nil else { return }
        if let framing = cand.hevcFraming, firstVideoPacketsCarryRPU(index: index, framing: framing) {
            EngineLog.emitLazy("[Demuxer] stream=\(index): untagged SD video carries Dolby Vision RPU, not read as BT.601", category: .demux); return
        }
        let g = cand.guess
        _ = withStream(at: index) { s in
            guard let par = s.pointee.codecpar else { return }
            par.pointee.color_primaries = g.primaries; par.pointee.color_trc = g.transfer; par.pointee.color_space = g.matrix
        }
        let name = switch g.primaries { case AVCOL_PRI_BT470BG: "EBU"; case AVCOL_PRI_SMPTE170M: "SMPTE-C"; default: "BT.709" }
        EngineLog.emitLazy("[Demuxer] stream=\(index): untagged SD video read as BT.601 (\(name) primaries)", category: .demux)
    }
    static func isRGBPixelFormat(_ format: Int32) -> Bool {
        format >= 0 && (av_pix_fmt_desc_get(AVPixelFormat(rawValue: format)).map { ($0.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB)) != 0 } ?? false)
    }
    private func firstVideoPacketsCarryRPU(index: Int32, framing: VideoNALFraming) -> Bool {
        var videoPackets = 0, found = false
        try? peekPackets(maxPackets: Self.alternativeTransferPacketBudget) { pkt in
            guard pkt.pointee.stream_index == index, let data = pkt.pointee.data else { return false }
            videoPackets += 1
            found = DolbyVisionLayerUnits.rpu(in: UnsafeRawBufferPointer(start: data, count: Int(pkt.pointee.size)), framing: framing) != nil
            return found || videoPackets >= Self.alternativeTransferVideoPacketBudget
        }
        return found
    }
    func resolveStreamInfo() {
        accessLock.withLock {
            guard let ctx = formatContext else { return }
            reclassifyAttachedPictures(ctx)
            let parked = parkUnnamedAttachments(ctx)
            _ = avformat_find_stream_info(ctx, nil)
            for i in parked where i < Int(ctx.pointee.nb_streams) { ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_id = AV_CODEC_ID_NONE }
            refreshStreamTableLocked(rebuildTracks: true)
        }
    }
    func streamCodecUnresolved(at index: Int32) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
                  let par = ctx.pointee.streams[Int(index)]?.pointee.codecpar else { return true }
            return par.pointee.codec_id == AV_CODEC_ID_NONE
        }
    }
    private func logStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        #if DEBUG
        EngineLog.emitLazy("[Demuxer] Opened: \(ctx.pointee.nb_streams) streams, duration=\(ctx.pointee.duration) us", category: .demux)
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let par = ctx.pointee.streams[i]?.pointee.codecpar else { continue }
            let t = switch par.pointee.codec_type { case AVMEDIA_TYPE_VIDEO: "video"; case AVMEDIA_TYPE_AUDIO: "audio"; case AVMEDIA_TYPE_SUBTITLE: "subtitle"; default: "other" }
            EngineLog.emitLazy("[Demuxer]   stream[\(i)] type=\(t) codec=\(String(cString: avcodec_get_name(par.pointee.codec_id))) \(par.pointee.width)x\(par.pointee.height)", category: .demux)
        }
        #endif
    }

    // MARK: - Duration, Metadata, Chapters & Cached Track Accessors

    var duration: Double {
        Self.effectiveDurationSeconds(
            declared: openProfile.declaredDurationSeconds,
            readerDuration: (avioProvider as? CustomIOReaderBridge)?.timeSeekableReader?.mediaDuration,
            discTitle: selectedDiscTitleDurationSeconds, container: containerSpanSecondsLatched())
    }
    private func containerSpanSecondsLatched() -> Double {
        guard let ctx = formatContext else { return 0 }
        guard let shape = Self.ambiguousSpanShape(ctx) else { return Self.declaredDurationSeconds(ctx) }
        if let latched = spanLatchLock.withLock({ containerSpanLatch }) { return latched }
        guard accessLock.try() else { return shape.declared }
        defer { accessLock.unlock() }
        guard let lockedCtx = formatContext else { return shape.declared }
        return containerSpanSecondsLocked(lockedCtx)
    }
    private func containerSpanSecondsLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        guard let shape = Self.ambiguousSpanShape(ctx) else { return Self.declaredDurationSeconds(ctx) }
        if let latched = spanLatchLock.withLock({ containerSpanLatch }) { return latched }
        let index = Self.indexedKeyframeExtent(ctx)
        let seconds = Self.containerSpanSeconds(declared: shape.declared, start: shape.start, firstIndexedKeyframe: index?.first,
                                                lastIndexedKeyframe: index?.last, largestIndexGap: index?.largestGap ?? 0)
        guard seconds != shape.declared else { return seconds }
        EngineLog.emitLazy("[Demuxer] AE#1236 container duration \(String(format: "%.3f", shape.declared))s is end timestamp (start=\(String(format: "%.3f", shape.start))s, lastKF=\(String(format: "%.3f", index?.last ?? 0))s); duration=\(String(format: "%.3f", seconds))s", category: .demux)
        spanLatchLock.withLock { containerSpanLatch = seconds }
        return seconds
    }
    private static func declaredDurationSeconds(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0
    }
    private static func ambiguousSpanShape(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> (declared: Double, start: Double)? {
        let start = ctx.pointee.start_time
        guard start != Int64.min, start > 0, ctx.pointee.duration > start,
              let name = ctx.pointee.iformat?.pointee.name, strstr(name, "matroska") != nil else { return nil }
        let startSec = Double(start) / Double(AV_TIME_BASE)
        return startSec > spanMinimumTolerance ? (declaredDurationSeconds(ctx), startSec) : nil
    }
    func loadIndexForAmbiguousDuration(timeout: TimeInterval = 10) {
        let startSec: Double? = accessLock.withLock {
            guard let ctx = formatContext, timeSeekableReader == nil,
                  let shape = Self.ambiguousSpanShape(ctx), containerSpanSecondsLocked(ctx) == shape.declared else { return nil }
            return shape.start
        }
        guard let startSec, isSourceSeekable else { return }
        beginIndexPass(); let loaded = seekBounded(to: startSec, timeout: timeout); endIndexPass()
        EngineLog.emitLazy("[Demuxer] AE#1236 index load for ambiguous Matroska duration: \(loaded ? "done" : "capped"), duration=\(String(format: "%.3f", duration))s", category: .demux)
    }
    var indexPrewarmTargetSeconds: Double {
        let first = accessLock.withLock { formatContext.flatMap { Self.indexedKeyframeExtent($0)?.first } } ?? 0
        return (first.isFinite && first > 0 ? first : 0) + HLSVideoEngine.cuePrewarmTargetSeconds
    }
    private static func indexedKeyframeExtent(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> (first: Double, last: Double, largestGap: Double)? {
        let best = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        var order: [Int] = best >= 0 ? [Int(best)] : []
        order += (0..<Int(ctx.pointee.nb_streams)).filter { $0 != Int(best) }
        for i in order {
            guard let s = ctx.pointee.streams[i] else { continue }
            let tb = s.pointee.time_base, count = avformat_index_get_entries_count(s)
            guard tb.num > 0, tb.den > 0, count > 0 else { continue }
            let scale = Double(tb.num) / Double(tb.den)
            var times = (0..<count).compactMap { e -> Double? in
                guard let entry = avformat_index_get_entry(s, e), entry.pointee.flags & 0x0001 != 0,
                      entry.pointee.timestamp != Int64.min else { return nil }
                return Double(entry.pointee.timestamp) * scale
            }
            guard !times.isEmpty else { continue }
            times.sort()
            return (times[0], times[times.count - 1], zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0)
        }
        return nil
    }
    nonisolated static let spanMinimumTolerance: Double = 30
    nonisolated static func containerSpanSeconds(
        declared: Double, start: Double, firstIndexedKeyframe: Double?, lastIndexedKeyframe: Double?, largestIndexGap: Double
    ) -> Double {
        guard declared > 0, start > 0, declared > start, largestIndexGap > 0,
              let first = firstIndexedKeyframe, let last = lastIndexedKeyframe,
              first >= start, last > first, last <= declared else { return declared }
        let span = declared - start, tol = max(spanMinimumTolerance, 2 * largestIndexGap)
        guard (last - first) / span >= 0.5, start > tol, declared - last <= tol else { return declared }
        return span
    }
    var bitRate: Int64 {
        guard let ctx = formatContext else { return 0 }
        let declared = ctx.pointee.bit_rate
        guard declared > 0, let titleSec = selectedDiscTitleDurationSeconds, let pb = ctx.pointee.pb else { return declared }
        let size = avio_size(pb)
        return size > 0 ? Self.discBitRate(sizeBytes: size, titleSeconds: titleSec, fallback: declared) : declared
    }
    static func discBitRate(sizeBytes: Int64, titleSeconds: Double, fallback: Int64) -> Int64 {
        let rate = (Double(sizeBytes) * 8 / titleSeconds).rounded()
        return (rate.isFinite && rate >= 0 && rate < 9.2e18) ? Int64(rate) : fallback
    }
    var formatStartTime: Int64 { formatContext?.pointee.start_time ?? 0 }

    /// Fast-path cached snapshot reads: `refreshStreamTableLocked` keeps `trackSnapshot` current across
    /// open, `resolveStreamInfo`, mid-stream stream additions, and close without taking `accessLock`.
    private func answeredFromStreams<T>(_ field: KeyPath<TrackSnapshot, T>) -> T {
        streamTableLock.withLock { trackSnapshot[keyPath: field] }
    }
    var videoStreamIndex: Int32 { answeredFromStreams(\.videoStreamIndex) }
    var audioStreamIndex: Int32 { answeredFromStreams(\.audioStreamIndex) }
    var firstAudioStreamIndexByType: Int32 { answeredFromStreams(\.firstAudioStreamIndexByType) }
    func audioTrackInfos() -> [TrackInfo] { answeredFromStreams(\.audioTracks) }
    func subtitleTrackInfos() -> [TrackInfo] { answeredFromStreams(\.subtitleTracks) }
    func subtitleStreamIndices() -> Set<Int32> { answeredFromStreams(\.subtitleStreamIndices) }
    func splitDisplaySetSubtitleStreamIndices() -> Set<Int32> { answeredFromStreams(\.splitDisplaySetSubtitleStreamIndices) }
    func isVideoStream(_ index: Int32) -> Bool { streamMatchesType(index, AVMEDIA_TYPE_VIDEO) }
    func isAudioStream(_ index: Int32) -> Bool { streamMatchesType(index, AVMEDIA_TYPE_AUDIO) }
    private func streamMatchesType(_ index: Int32, _ type: AVMediaType) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
                  let s = ctx.pointee.streams[Int(index)] else { return false }
            return s.pointee.codecpar.pointee.codec_type == type
        }
    }

    /// Single-pass snapshot builder replacing 5 redundant loops over `nb_streams`.
    private func buildTrackSnapshotLocked() -> TrackSnapshot {
        guard let ctx = formatContext else { return TrackSnapshot() }
        var bestVideo = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        if let layers = doviLayers, bestVideo == layers.enhancement { bestVideo = layers.base }
        let bestAudio = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0))
        let isTS = ctx.pointee.iformat?.pointee.name.map { String(cString: $0).split(separator: ",").contains("mpegts") } ?? false
        var firstAudio: Int32 = -1, audioTracks: [TrackInfo] = [], subtitleTracks: [TrackInfo] = []
        var subIndices: Set<Int32> = [], splitSubs: Set<Int32> = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar else { continue }
            switch par.pointee.codec_type {
            case AVMEDIA_TYPE_AUDIO:
                if firstAudio < 0 { firstAudio = Int32(i) }
                audioTracks.append(trackInfo(from: s, index: i))
            case AVMEDIA_TYPE_SUBTITLE:
                subtitleTracks.append(trackInfo(from: s, index: i))
                subIndices.insert(Int32(i))
                if isTS && par.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE { splitSubs.insert(Int32(i)) }
            default: break
            }
        }
        return TrackSnapshot(videoStreamIndex: bestVideo, audioStreamIndex: bestAudio,
                             firstAudioStreamIndexByType: firstAudio, audioTracks: audioTracks,
                             subtitleTracks: subtitleTracks, subtitleStreamIndices: subIndices,
                             splitDisplaySetSubtitleStreamIndices: splitSubs)
    }
    func prefetchPacingStreamIndex() -> Int32 {
        accessLock.withLock {
            guard let ctx = formatContext else { return -1 }
            var audioFallback: Int32 = -1
            for i in 0..<Int(ctx.pointee.nb_streams) {
                guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar,
                      !Self.isAttachedPicture(disposition: s.pointee.disposition) else { continue }
                if par.pointee.codec_type == AVMEDIA_TYPE_VIDEO { return Int32(i) }
                if par.pointee.codec_type == AVMEDIA_TYPE_AUDIO && audioFallback < 0 { audioFallback = Int32(i) }
            }
            return audioFallback
        }
    }
    static func isMPEGTS(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        ctx.pointee.iformat.map { String(cString: $0.pointee.name) == "mpegts" } ?? false
    }
    var containerFormatName: String? { formatContext?.pointee.iformat?.pointee.name.map { String(cString: $0) } }
    var isFragmentedMP4Container: Bool { containerFormatName?.split(separator: ",").contains("mp4") == true }
    func mediaMetadata() -> MediaMetadata {
        accessLock.withLock {
            guard let ctx = formatContext else { return MediaMetadata(title: nil, artist: nil, album: nil, artworkData: nil) }
            let d = ctx.pointee.metadata
            return MediaMetadata.from(title: metadataValue(d, key: "title"), artist: metadataValue(d, key: "artist"),
                                      album: metadataValue(d, key: "album"), albumArtist: metadataValue(d, key: "album_artist"),
                                      artworkData: attachedPictureData())
        }
    }

    struct RawContainerChapter: Equatable { let start: Double, end: Double; let title: String? }
    static func chapterInfos(from raw: [RawContainerChapter], containerDuration: Double?) -> [ChapterInfo] {
        let sorted = raw.sorted { $0.start < $1.start }
        return sorted.enumerated().map { i, ch in
            let end = i + 1 < sorted.count ? sorted[i + 1].start
                : (ch.end > ch.start ? ch.end : ((containerDuration.flatMap { $0 > ch.start ? $0 : nil }) ?? ch.start))
            let trimmed = ch.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ChapterInfo(id: i, name: (trimmed?.isEmpty == false) ? trimmed! : "Chapter \(i + 1)",
                               startSeconds: ch.start, durationSeconds: Swift.max(0, end - ch.start))
        }
    }

    struct ContainerChapterSource: Equatable {
        let chapters: [RawContainerChapter], containerDuration: Double?, formatStartSeconds: Double, sourceStartOrigin: Double
        func withContainerDuration(_ seconds: Double) -> Self {
            Self(chapters: chapters, containerDuration: seconds, formatStartSeconds: formatStartSeconds, sourceStartOrigin: sourceStartOrigin)
        }
    }
    func containerChapterSource() -> ContainerChapterSource? {
        accessLock.withLock {
            guard let ctx = formatContext, ctx.pointee.nb_chapters > 0, let list = ctx.pointee.chapters else { return nil }
            let raw = (0..<Int(ctx.pointee.nb_chapters)).compactMap { i -> RawContainerChapter? in
                guard let ch = list[i]?.pointee, ch.time_base.den > 0, ch.time_base.num > 0, ch.start != Int64.min else { return nil }
                let scale = Double(ch.time_base.num) / Double(ch.time_base.den)
                let start = Swift.max(0, Double(ch.start) * scale)
                return RawContainerChapter(start: start, end: ch.end != Int64.min ? Double(ch.end) * scale : start,
                                           title: metadataValue(ch.metadata, key: "title"))
            }
            guard !raw.isEmpty else { return nil }
            let span = containerSpanSecondsLocked(ctx), fs = ctx.pointee.start_time
            return ContainerChapterSource(chapters: raw, containerDuration: span > 0 ? span : nil,
                                          formatStartSeconds: fs != Int64.min && fs > 0 ? Double(fs) / Double(AV_TIME_BASE) : 0,
                                          sourceStartOrigin: sourceStartOriginLocked(ctx))
        }
    }
    static func chapterInfos(_ source: ContainerChapterSource, origin: Double) -> [ChapterInfo] {
        let sorted = source.chapters.sorted { $0.start < $1.start }
        let onContent = sorted.enumerated().compactMap { i, ch -> RawContainerChapter? in
            if origin > 0 {
                let effEnd = i + 1 < sorted.count ? sorted[i + 1].start
                    : (ch.end > ch.start ? ch.end : Swift.max(ch.start, source.containerDuration.map { $0 + origin } ?? ch.start))
                guard effEnd > origin else { return nil }
            }
            return RawContainerChapter(start: Swift.max(0, ch.start - origin), end: Swift.max(0, ch.end - origin), title: ch.title)
        }
        return chapterInfos(from: onContent, containerDuration: source.containerDuration)
    }
    private func attachedPictureData() -> Data? {
        guard let ctx = formatContext else { return nil }
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let s = ctx.pointee.streams[i], (s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0 else { continue }
            let pkt = s.pointee.attached_pic
            return (pkt.size > 0 && pkt.data != nil) ? Data(bytes: pkt.data!, count: Int(pkt.size)) : nil
        }
        return nil
    }
    private func splitASSHeader(_ extradata: Data, streamIndex: Int) -> (String?, [ASSHeaderEvent]) {
        if let c = assHeaderSplitLock.withLock({ assHeaderSplits[streamIndex] }), c.extradata == extradata { return (c.header, c.events) }
        let pair: (String?, [ASSHeaderEvent]) = String(data: extradata, encoding: .utf8)
            .map { ASSHeaderEvents.split($0.replacingOccurrences(of: "\0", with: "")) } ?? (nil, [])
        assHeaderSplitLock.withLock { assHeaderSplits[streamIndex] = (extradata, pair.0, pair.1) }
        return pair
    }
    private func trackInfo(from stream: UnsafeMutablePointer<AVStream>, index: Int) -> TrackInfo {
        let par = stream.pointee.codecpar!, codecID = par.pointee.codec_id
        let codecName = avcodec_find_decoder(codecID).map { String(cString: $0.pointee.name) }
            ?? avcodec_get_name(codecID).map { String(cString: $0) } ?? "unknown"
        let lang = Self.resolvedLanguage(declared: metadataValue(stream.pointee.metadata, key: "language"),
                                         streamID: stream.pointee.id, discLanguages: discStreamLanguages)
        let title = metadataValue(stream.pointee.metadata, key: "title")
        let name = (title?.isEmpty == false) ? title! : (lang.map { "\($0.uppercased()) (\(codecName))" } ?? "Track \(index) (\(codecName))")
        let disp = stream.pointee.disposition, isAudio = par.pointee.codec_type == AVMEDIA_TYPE_AUDIO
        var assHeader: String? = nil, headerEvents: [ASSHeaderEvent] = []
        if (codecID == AV_CODEC_ID_ASS || codecID == AV_CODEC_ID_SSA), let ed = par.pointee.extradata, par.pointee.extradata_size > 0 {
            (assHeader, headerEvents) = splitASSHeader(Data(bytes: ed, count: Int(par.pointee.extradata_size)), streamIndex: index)
        }
        var info = TrackInfo(
            id: index, name: name, codec: codecName, language: lang, channels: Int(par.pointee.ch_layout.nb_channels),
            bitrate: declaredBitrate(stream: stream), isDefault: (disp & AV_DISPOSITION_DEFAULT) != 0,
            isForced: (disp & AV_DISPOSITION_FORCED) != 0, isHearingImpaired: (disp & AV_DISPOSITION_HEARING_IMPAIRED) != 0,
            isCommentary: (disp & AV_DISPOSITION_COMMENT) != 0, isVisualImpaired: (disp & AV_DISPOSITION_VISUAL_IMPAIRED) != 0,
            isAtmos: codecID == AV_CODEC_ID_EAC3 && par.pointee.profile == 30, assHeader: assHeader,
            sampleRate: isAudio ? Int(par.pointee.sample_rate) : 0, bitsPerSample: isAudio ? Int(max(par.pointee.bits_per_raw_sample, 0)) : 0,
            sampleFormat: isAudio ? Self.sampleFormatName(par.pointee.format) : nil,
            channelLayout: isAudio ? Self.channelLayoutDescription(&par.pointee.ch_layout) : nil,
            profile: VideoStreamFormat.profileName(codecID: codecID, profile: par.pointee.profile))
        if let title, !title.isEmpty { info.sourceTitle = title }
        info.headerEvents = headerEvents
        return info
    }
    static func sampleFormatName(_ raw: Int32) -> String? {
        let fmt = AVSampleFormat(rawValue: raw)
        return fmt != AV_SAMPLE_FMT_NONE ? av_get_sample_fmt_name(fmt).map { String(cString: $0) } : nil
    }
    static func channelLayoutDescription(_ layout: UnsafePointer<AVChannelLayout>) -> String? {
        guard layout.pointee.nb_channels > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: 512)
        guard av_channel_layout_describe(layout, &buf, buf.count) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    static func resolvedLanguage(declared: String?, streamID: Int32, discLanguages: [Int: String]) -> String? {
        isUndeterminedLanguage(declared) ? (discLanguages[Int(streamID)] ?? declared) : declared
    }
    static func isUndeterminedLanguage(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespaces).lowercased(), !v.isEmpty else { return true }
        return v == "und" || v == "undetermined"
    }
    func fontAttachmentInfos() -> [FontAttachment] {
        accessLock.withLock {
            guard let ctx = formatContext else { return [] }
            return (0..<Int(ctx.pointee.nb_streams)).compactMap { i -> FontAttachment? in
                guard let s = ctx.pointee.streams[i], let par = s.pointee.codecpar,
                      par.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT, let ed = par.pointee.extradata, par.pointee.extradata_size > 0 else { return nil }
                let file = metadataValue(s.pointee.metadata, key: "filename"), mime = metadataValue(s.pointee.metadata, key: "mimetype")
                guard FontAttachment.isFontPayload(mimeType: mime, filename: file) else { return nil }
                let ext = switch mime?.lowercased() {
                case "font/otf", "application/vnd.ms-opentype", "application/x-font-otf": "otf"
                case "font/collection": "ttc"
                default: "ttf"
                }
                return FontAttachment(filename: file ?? "font-\(i).\(ext)", mimeType: mime ?? "", data: Data(bytes: ed, count: Int(par.pointee.extradata_size)))
            }
        }
    }
    private func metadataValue(_ dict: OpaquePointer?, key: String, flags: Int32 = 0) -> String? {
        dict.flatMap { av_dict_get($0, key, nil, flags) }.map { String(cString: $0.pointee.value) }
    }
    func declaredBitrate(stream: UnsafeMutablePointer<AVStream>) -> Int64 {
        Self.resolveBitrate(codecparBitrate: Int64(stream.pointee.codecpar.pointee.bit_rate),
                            bpsTag: metadataValue(stream.pointee.metadata, key: "BPS", flags: Int32(AV_DICT_IGNORE_SUFFIX)))
    }
    static func resolveBitrate(codecparBitrate: Int64, bpsTag: String?) -> Int64 {
        if codecparBitrate > 0 { return codecparBitrate }
        return bpsTag.flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 > 0 ? $0 : nil } ?? 0
    }
    func stream(at index: Int32) -> UnsafeMutablePointer<AVStream>? {
        guard index >= 0 else { return nil }
        return streamTableLock.withLock { Int(index) < streamTable.count ? streamTable[Int(index)] : nil }
    }
    private func refreshStreamTableLocked(rebuildTracks: Bool = false) {
        var table: [UnsafeMutablePointer<AVStream>] = []
        if let ctx = formatContext, let streams = ctx.pointee.streams {
            let count = Int(ctx.pointee.nb_streams); table.reserveCapacity(count)
            for i in 0..<count { guard let s = streams[i] else { break }; table.append(s) }
        }
        let snapshot = (rebuildTracks || table.count != streamTableSize || formatContext == nil) ? buildTrackSnapshotLocked() : nil
        streamTableSize = table.count
        streamTableLock.withLock { streamTable = table; if let snapshot { trackSnapshot = snapshot } }
    }
    func withStream<T>(at index: Int32, _ body: (UnsafeMutablePointer<AVStream>) -> T) -> T? {
        guard index >= 0 else { return nil }
        let stream: UnsafeMutablePointer<AVStream>? = streamTableLock.withLock {
            guard Int(index) < streamTable.count else { return nil }
            streamUsers += 1; return streamTable[Int(index)]
        }
        guard let stream else { return nil }
        defer { streamTableLock.withLock { streamUsers -= 1; if streamUsers == 0 { streamTableLock.broadcast() } } }
        return body(stream)
    }
    func discardAllStreamsExcept(_ keep: Set<Int32>, pacing: Int32 = -1) {
        accessLock.withLock {
            guard let ctx = formatContext else { return }
            for i in 0..<Int32(ctx.pointee.nb_streams) {
                guard let s = ctx.pointee.streams[Int(i)] else { continue }
                if keep.contains(i) || (doviLayers.map { i == $0.enhancement && keep.contains($0.base) } ?? false)
                    || (dvdCellFold && s.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_DVD_NAV) {
                    s.pointee.discard = AVDISCARD_DEFAULT
                } else {
                    s.pointee.discard = (i == pacing) ? AVDISCARD_NONKEY : AVDISCARD_ALL
                }
            }
        }
    }

    // MARK: - Keyframe Index & Packet Reading

    func indexedKeyframes(streamIndex: Int32) -> [Int64] { indexedKeyframeEntries(streamIndex: streamIndex).map(\.pts) }
    func lazyFragmentKeyframeEntries(streamIndex: Int32) -> [(pts: Int64, pos: Int64)]? {
        accessLock.withLock {
            guard let access = fragmentRandomAccess, let ctx = formatContext,
                  streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams), let s = ctx.pointee.streams[Int(streamIndex)],
                  UInt32(truncatingIfNeeded: s.pointee.id) == access.trackID, s.pointee.time_base.num == 1,
                  Int64(s.pointee.time_base.den) == Int64(access.timescale), access.times.count >= 2 else { return nil }
            let indexed = (0..<avformat_index_get_entries_count(s)).compactMap { i -> Int64? in
                guard let e = avformat_index_get_entry(s, i), e.pointee.flags & 0x0001 != 0 else { return nil }
                return e.pointee.timestamp
            }
            guard let shift = FragmentedMP4RandomAccess.shiftOntoIndex(times: access.times, indexedKeyframes: indexed) else { return nil }
            let tb = s.pointee.time_base, comp = compositionRepair?.decodeTimestampOffset
            let result = zip(access.times, access.moofOffsets).compactMap { raw, moof -> (pts: Int64, pos: Int64)? in
                let t = raw + shift
                guard Self.isPlausibleIndexTimestamp(t, timeBase: tb),
                      let folded = normalizedTimestamp(t, pos: moof, timeBase: tb),
                      let placed = Self.offsetIndexTimestamp(folded, by: comp) else { return nil }
                return (placed, moof)
            }
            return result.count >= 2 ? result : nil
        }
    }
    func indexedKeyframeEntries(streamIndex: Int32) -> [(pts: Int64, pos: Int64)] {
        accessLock.withLock {
            let comp = compositionRepair?.decodeTimestampOffset
            guard let ctx = formatContext, streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams),
                  let s = ctx.pointee.streams[Int(streamIndex)] else { return [] }
            let tb = s.pointee.time_base
            return (0..<avformat_index_get_entries_count(s)).compactMap { i -> (pts: Int64, pos: Int64)? in
                guard let e = avformat_index_get_entry(s, i), e.pointee.flags & 0x0001 != 0,
                      Self.isPlausibleIndexTimestamp(e.pointee.timestamp, timeBase: tb),
                      let folded = normalizedTimestamp(e.pointee.timestamp, pos: e.pointee.pos, timeBase: tb),
                      let placed = Self.offsetIndexTimestamp(folded, by: comp) else { return nil }
                return (placed, e.pointee.pos)
            }
        }
    }
    var indexedKeyframeAdvanceTicks: Int64 { accessLock.withLock { compositionRepair?.keyframeAdvanceTicks ?? 0 } }
    func readPacket(isCurrent: @Sendable () -> Bool = { true }) throws -> UnsafeMutablePointer<AVPacket>? {
        try accessLock.withLock {
            if !peekedPackets.isEmpty { guard isCurrent() else { throw CancellationError() }; return peekedPackets.removeFirst() }
            return try readPipelinePacketLocked(isCurrent: isCurrent)
        }
    }
    func peekPackets(maxPackets: Int, _ inspect: (UnsafeMutablePointer<AVPacket>) -> Bool) throws {
        try accessLock.withLock {
            for index in 0..<maxPackets {
                if index == peekedPackets.count {
                    guard let pkt = try readPipelinePacketLocked() else { return }
                    peekedPackets.append(pkt)
                }
                if inspect(peekedPackets[index]) { return }
            }
        }
    }
    private func dropPeekedPacketsLocked() {
        for held in peekedPackets { var p: UnsafeMutablePointer<AVPacket>? = held; trackedPacketFree(&p) }
        peekedPackets.removeAll()
    }
    private func readPipelinePacketLocked(isCurrent: @Sendable () -> Bool = { true }) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            guard isCurrent() else { throw CancellationError() }
            if let held = compositionRepair?.dequeue() { return boundTimestampsLocked(held) }
            guard let pkt = try readPacketLocked() else {
                compositionRepair?.endOfStream()
                return compositionRepair?.dequeue().map { boundTimestampsLocked($0) }
            }
            guard let repair = armCompositionRepairIfNeeded(), repair.ingest(pkt) else { return boundTimestampsLocked(pkt) }
        }
    }
    func decideCompositionOffsetRepair() { accessLock.withLock { decideCompositionRepairLocked() } }
    private func noteCompositionRepairSeekLocked() {
        if !compositionRepairEvaluated { decideCompositionRepairLocked() }
        compositionRepair?.noteSeek()
    }
    private func decideCompositionRepairLocked() {
        guard let repair = armCompositionRepairIfNeeded(), !repair.isDecided else { return }
        while !repair.isDecided {
            guard let pkt = try? readPacketLocked() else { repair.endOfStream(); return }
            if !repair.ingest(pkt) { repair.enqueueFront(pkt); return }
        }
    }
    private func armCompositionRepairIfNeeded() -> (any H264TimestampRepairSession)? {
        if compositionRepairEvaluated { return compositionRepair }
        compositionRepairEvaluated = true
        guard let ctx = formatContext, !DemuxerOpenProfile.labelsWithoutCompositionRepair.contains(openProfile.readerLabel), isSourceSeekable else { return nil }
        let idx = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        guard idx >= 0, idx < Int32(ctx.pointee.nb_streams), let s = ctx.pointee.streams[Int(idx)], s.pointee.discard != AVDISCARD_ALL else { return nil }
        let ladderStart = (avformat_index_get_entries_count(s) > 0 ? avformat_index_get_entry(s, 0) : nil)
            .flatMap { Self.isPlausibleIndexTimestamp($0.pointee.timestamp, timeBase: s.pointee.time_base) ? $0.pointee.timestamp : nil } ?? Int64.min
        compositionRepair = H264CompositionOffsetRepairSession(containerFormatName: containerFormatName, stream: s, streamIndex: idx, ladderStart: ladderStart)
            ?? H264MatroskaSlotPermutationSession(containerFormatName: containerFormatName, stream: s, streamIndex: idx)
        return compositionRepair
    }
    private func readPacketLocked() throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            if let ready = releaseDolbyVisionBaseLocked() { return ready }
            guard var read = try readDemuxedPacketLocked() else { return releaseDolbyVisionBaseLocked(atEnd: true) }
            if let layers = doviLayers { guard let out = foldDolbyVisionLayersLocked(read, layers) else { continue }; read = out }
            if dvdCellFold, adoptDVDNav(read) { var o: UnsafeMutablePointer<AVPacket>? = read; trackedPacketFree(&o); continue }
            let index = read.pointee.stream_index
            guard subpictureAssemblers[index] != nil else { return read }
            var packet: UnsafeMutablePointer<AVPacket>? = read
            let timing = DVDSubpictureAssembler.Timing(pts: read.pointee.pts, dts: read.pointee.dts, pos: read.pointee.pos, duration: read.pointee.duration)
            guard let unit = subpictureAssemblers[index]?.ingest(UnsafeRawBufferPointer(start: read.pointee.data, count: Int(max(0, read.pointee.size))), timing: timing) else {
                trackedPacketFree(&packet); continue
            }
            guard let joined = trackedPacketAlloc() else { trackedPacketFree(&packet); return nil }
            var out: UnsafeMutablePointer<AVPacket>? = joined
            guard let sz = Int32(exactly: unit.data.count), av_new_packet(joined, sz) >= 0, av_packet_copy_props(joined, read) >= 0 else {
                trackedPacketFree(&out); trackedPacketFree(&packet); continue
            }
            unit.data.withUnsafeBytes { joined.pointee.data.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: unit.data.count) }
            joined.pointee.stream_index = index; joined.pointee.pts = unit.timing.pts; joined.pointee.dts = unit.timing.dts
            joined.pointee.pos = unit.timing.pos; joined.pointee.duration = unit.timing.duration
            trackedPacketFree(&packet); return joined
        }
    }
    private func resetSubpictureAssembly() {
        dropHeldDolbyVisionBaseLocked()
        for key in subpictureAssemblers.keys { subpictureAssemblers[key]?.reset() }
    }
    @discardableResult
    private func boundTimestampsLocked(_ pkt: UnsafeMutablePointer<AVPacket>) -> UnsafeMutablePointer<AVPacket> {
        guard let ctx = formatContext else { return pkt }
        let idx = Int(pkt.pointee.stream_index)
        let tb = (idx >= 0 && idx < Int(ctx.pointee.nb_streams)) ? ctx.pointee.streams[idx]?.pointee.time_base : nil
        let pts = pkt.pointee.pts, dts = pkt.pointee.dts, dur = pkt.pointee.duration
        if SourceTimestampBounds.sanitize(pkt, timeBase: tb ?? AVRational(num: 0, den: 0)), !implausibleTimestampLogged {
            implausibleTimestampLogged = true
            EngineLog.emitLazy("[Demuxer] stream \(idx) carries out-of-range timestamp (pts=\(pts) dts=\(dts) duration=\(dur)), treated as unset", category: .demux)
        }
        return pkt
    }
    static func readFailureCode(_ ret: Int32, closeRequested: Bool) -> Int32? {
        ret == FFmpegErr.eof ? (closeRequested ? FFmpegErr.exit : nil) : ret
    }
    private func readDemuxedPacketLocked() throws -> UnsafeMutablePointer<AVPacket>? {
        guard let ctx = formatContext else { return nil }
        try probeControl?.willReadPacket()
        var packet: UnsafeMutablePointer<AVPacket>? = trackedPacketAlloc()
        guard packet != nil else { return nil }
        if let source = fragmentedSegmentSource, let pb = ctx.pointee.pb,
           FragmentedLiveIndexTrim.trimIfAtSegmentBoundary(pb, source: source) {
            fragmentIndexTrimCount += 1
            if fragmentIndexTrimCount == 1 { EngineLog.emitLazy("[Demuxer] fMP4 live: dropping mp4 demuxer index at each segment end", category: .demux) }
        }
        let ret = av_read_frame(ctx, packet)
        if Int(ctx.pointee.nb_streams) != streamTableSize {
            if keepsUnnamedDataDiscarded { _ = parkUnnamedDataStreams(ctx, from: streamTableSize) }
            refreshStreamTableLocked()
        }
        do { try probeControl?.check(); if ret >= 0, let packet { try probeControl?.receivedPacket(packet) } }
        catch { trackedPacketFree(&packet); throw error }
        if ret < 0 {
            trackedPacketFree(&packet)
            guard let code = Self.readFailureCode(ret, closeRequested: isCloseRequested) else { return nil }
            if Self.isMissingKeyID(code: code, ioError: ctx.pointee.pb?.pointee.error ?? 0, decryption: openProfile.decryption) { throw DemuxerError.decryptionFailed }
            throw DemuxerError.readFailed(code: code)
        }
        if let pkt = packet, av_packet_get_side_data(pkt, AV_PKT_DATA_ENCRYPTION_INFO, nil) != nil {
            trackedPacketFree(&packet); throw DemuxerError.encryptedWithoutKey
        }
        if let pkt = packet {
            boundTimestampsLocked(pkt)
            if !generatedPTSStreams.isEmpty, generatedPTSStreams.contains(pkt.pointee.stream_index) { pkt.pointee.pts = Int64.min }
            if !clipTimeline.isEmpty { foldClipPacketLocked(pkt, in: ctx) }
        }
        return packet
    }
    private func foldClipPacketLocked(_ pkt: UnsafeMutablePointer<AVPacket>, in ctx: UnsafeMutablePointer<AVFormatContext>) {
        let si = Int(pkt.pointee.stream_index)
        guard si >= 0, si < Int(ctx.pointee.nb_streams), let st = ctx.pointee.streams[si] else { return }
        let idx = ClipSpan.index(forPos: pkt.pointee.pos, in: clipTimeline, fallback: lastClipIndex), cleanForward = (idx == lastReadClipIdx + 1)
        lastClipIndex = idx
        let tb = st.pointee.time_base, tbSec = (tb.num > 0 && tb.den > 0) ? Double(tb.num) / Double(tb.den) : 0
        let rawRef = pkt.pointee.dts != Int64.min ? pkt.pointee.dts : pkt.pointee.pts
        let rawRefSec = (rawRef != Int64.min && tbSec > 0) ? Double(rawRef) * tbSec : Double.nan
        if idx == 0, clipBase0Sec.isNaN, rawRefSec.isFinite { clipBase0Sec = rawRefSec }
        var shift = 0.0, resolvedNow = false, usedObserved = false
        if idx > 0 {
            let cached = idx < clipResolvedShiftSec.count ? clipResolvedShiftSec[idx] : 0
            if cached.isFinite { shift = cached }
            else if cleanForward, clipBase0Sec.isFinite, rawRefSec.isFinite {
                shift = ClipFold.offsetSeconds(observedBaseSec: rawRefSec, base0Sec: clipBase0Sec, cumulativeBeforeSec: clipTimeline[idx].cumulativeBeforeSec)
                if idx < clipResolvedShiftSec.count { clipResolvedShiftSec[idx] = shift }
                resolvedNow = true; usedObserved = true
            } else { shift = clipTimeline[idx].predictedShiftSec }
        }
        if shift != 0, tbSec > 0 {
            let subTicks = Int64((shift / tbSec).rounded())
            if pkt.pointee.pts != Int64.min { pkt.pointee.pts &-= subTicks }
            if pkt.pointee.dts != Int64.min { pkt.pointee.dts &-= subTicks }
        }
        if idx != diagLastLoggedClipIndex || resolvedNow {
            diagLastLoggedClipIndex = idx
            let foldedSec = (pkt.pointee.dts != Int64.min && tbSec > 0) ? Double(pkt.pointee.dts) * tbSec : Double.nan
            EngineLog.emitLazy("[Demuxer] AE#105 clip -> idx=\(idx) stream=\(si) clean=\(cleanForward) rawBase=\(String(format: "%.3f", rawRefSec)) base0=\(String(format: "%.3f", clipBase0Sec)) shift=\(String(format: "%.3f", shift))s obs=\(usedObserved) foldedDts=\(String(format: "%.3f", foldedSec)) prev=\(String(format: "%.3f", diagPrevFoldedSec))", category: .demux)
        }
        if pkt.pointee.dts != Int64.min, tbSec > 0 { diagPrevFoldedSec = Double(pkt.pointee.dts) * tbSec }
        lastReadClipIdx = idx
    }

    // MARK: - Seeking & Repositioning

    @discardableResult
    func seek(to seconds: Double) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext, let ts = Self.ticks(forSeconds: seconds, timeBase: Self.avTimeBase) else { return false }
            noteCompositionRepairSeekLocked()
            if let reader = timeSeekableReader { return repositionTimeSeekableLocked(reader, ctx: ctx, seconds: seconds, streamIndex: -1) }
            guard beginByteSpaceRepositionLocked(ctx) else { return false }
            if seekByDiscMapsLocked(ctx, sourceSeconds: seconds) { return true }
            let ret = avformat_seek_file(ctx, -1, Int64.min, ts, Int64.max, 0)
            #if DEBUG
            if ret < 0 { EngineLog.emitLazy("[Demuxer] Seek to \(seconds)s failed: \(ret)", category: .demux) }
            #endif
            finishByteSpaceRepositionLocked(ctx); return ret >= 0
        }
    }
    static let keyframeBeforeMarginSeconds = 0.5
    func seek(toKeyframeBefore timestamp: Int64, streamIndex: Int32, timeBase: AVRational) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext, timeSeekableReader == nil, !isDiscSource,
                  streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams), timeBase.num > 0, timeBase.den > 0 else { return false }
            let aim = timestamp &- Int64(Self.keyframeBeforeMarginSeconds * Double(timeBase.den) / Double(timeBase.num))
            noteCompositionRepairSeekLocked()
            guard beginByteSpaceRepositionLocked(ctx) else { return false }
            return avformat_seek_file(ctx, streamIndex, Int64.min, aim, aim, 0) >= 0
        }
    }
    @discardableResult
    func seek(to timestamp: Int64, streamIndex: Int32) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext, streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams) else { return false }
            noteCompositionRepairSeekLocked()
            if let reader = timeSeekableReader, let tb = ctx.pointee.streams[Int(streamIndex)]?.pointee.time_base {
                guard tb.num > 0, tb.den > 0 else { return false }
                return repositionTimeSeekableLocked(reader, ctx: ctx, seconds: Double(timestamp) * Double(tb.num) / Double(tb.den), streamIndex: streamIndex)
            }
            guard beginByteSpaceRepositionLocked(ctx) else { return false }
            if let tb = ctx.pointee.streams[Int(streamIndex)]?.pointee.time_base, tb.num > 0, tb.den > 0,
               seekByDiscMapsLocked(ctx, sourceSeconds: Double(timestamp) * Double(tb.num) / Double(tb.den)) { return true }
            let ret = avformat_seek_file(ctx, streamIndex, timestamp, timestamp, Int64.max, 0)
            if ret < 0 {
                EngineLog.emitLazy("[Demuxer] Seek to stream \(streamIndex) timestamp \(timestamp) failed: \(ret)", category: .demux)
            } else if let s = ctx.pointee.streams[Int(streamIndex)], Self.forwardLandingCrossesUnreadFragment(ctx, stream: s, timestamp: timestamp) {
                let back = avformat_seek_file(ctx, streamIndex, Int64.min, timestamp, timestamp, 0)
                EngineLog.emitLazy("[Demuxer] AE#859: forward seek stream \(streamIndex) -> \(timestamp) crossed unread fragment; stepped back (ret=\(back))", category: .demux)
            }
            finishByteSpaceRepositionLocked(ctx); return ret >= 0
        }
    }
    private func repositionTimeSeekableLocked(_ reader: TimeSeekableIOReader, ctx: UnsafeMutablePointer<AVFormatContext>,
                                              seconds: Double, streamIndex: Int32) -> Bool {
        dropPeekedPacketsLocked()
        guard reader.seek(to: max(0, seconds - sourcePTSOriginSeconds(streamIndex: streamIndex))) else { return false }
        if let pb = ctx.pointee.pb { avio_flush(pb); pb.pointee.eof_reached = 0; pb.pointee.error = 0 }
        avformat_flush(ctx); resetSubpictureAssembly(); lastReadClipIdx = -1
        return true
    }
    private func beginByteSpaceRepositionLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard isSourceSeekable else { return false }
        dropPeekedPacketsLocked(); clearLatchedReadStateLocked(ctx); return true
    }
    private func finishByteSpaceRepositionLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        avformat_flush(ctx); clearLatchedReadStateLocked(ctx); resetSubpictureAssembly(); lastReadClipIdx = -1
        if Int(ctx.pointee.nb_streams) != streamTableSize { refreshStreamTableLocked() }
    }
    private func seekByDiscMapsLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        seekByDiscTableLocked(ctx, sourceSeconds: seconds) || seekByDVDTimeMapLocked(ctx, sourceSeconds: seconds)
    }
    private static func forwardLandingCrossesUnreadFragment(_ ctx: UnsafeMutablePointer<AVFormatContext>, stream: UnsafeMutablePointer<AVStream>, timestamp: Int64) -> Bool {
        guard let name = ctx.pointee.iformat?.pointee.name, String(cString: name).split(separator: ",").contains("mov") else { return false }
        let landing = av_index_search_timestamp(stream, timestamp, 0)
        guard landing >= 0 else { return false }
        let first = max(0, av_index_search_timestamp(stream, timestamp, AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY))
        guard landing > first else { return false }
        var timestamps: [Int64] = []; timestamps.reserveCapacity(Int(landing - first) + 1)
        for i in first...landing {
            guard let entry = avformat_index_get_entry(stream, i) else { return false }
            timestamps.append(entry.pointee.timestamp)
        }
        let tb = stream.pointee.time_base
        guard tb.num > 0, tb.den > 0 else { return false }
        return indexHasHole(timestamps, holeTicks: max(1, Int64(Double(tb.den) / Double(tb.num) * indexHoleSeconds)))
    }
    static let indexHoleSeconds = 0.5
    static func indexHasHole(_ timestamps: [Int64], holeTicks: Int64) -> Bool { zip(timestamps, timestamps.dropFirst()).contains { $1 &- $0 > holeTicks } }
    private func clearLatchedReadStateLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard !isCloseRequested, probeControl?.isStopped != true, let pb = ctx.pointee.pb else { return }
        pb.pointee.eof_reached = 0; pb.pointee.error = 0
    }
    var timeSeekableReader: TimeSeekableIOReader? { (avioProvider as? CustomIOReaderBridge)?.timeSeekableReader }
    var isDASHSource: Bool { (avioProvider as? CustomIOReaderBridge)?.isDASHSource ?? false }
    var dashRandomAccessStartsSeconds: [Double] { (avioProvider as? CustomIOReaderBridge)?.dashRandomAccessStartsSeconds ?? [] }
    var lazyFragmentRandomAccessStartsSeconds: [Double] { fragmentRandomAccess?.startsSeconds ?? [] }
    static let lazyFragmentIndexDisabled = ProcessInfo.processInfo.environment["AETHER_NO_LAZY_FRAGMENTS"] == "1"
    static let lazyFragmentIndexAvailable: Bool = {
        guard let format = av_find_input_format("mov") else { return false }
        var priv: UnsafePointer<AVClass>? = format.pointee.priv_class
        guard priv != nil else { return false }
        return withUnsafeMutablePointer(to: &priv) { av_opt_find(UnsafeMutableRawPointer($0), "lazy_frag_index", nil, 0, AV_OPT_SEARCH_FAKE_OBJ) != nil }
    }()
    var dashInterleaveLeadSeconds: Double { (avioProvider as? CustomIOReaderBridge)?.dashInterleaveLeadSeconds ?? 0 }
    var dashVideoSubsegmentSeconds: Double { (avioProvider as? CustomIOReaderBridge)?.dashVideoSubsegmentSeconds ?? 0 }
    private func sourcePTSOriginSeconds(streamIndex: Int32) -> Double {
        guard let ctx = formatContext else { return 0 }
        if streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams), let st = ctx.pointee.streams[Int(streamIndex)] {
            let start = st.pointee.start_time, tb = st.pointee.time_base
            if start != Int64.min, tb.num > 0, tb.den > 0 { return Double(start) * Double(tb.num) / Double(tb.den) }
        }
        return ctx.pointee.start_time != Int64.min ? Double(ctx.pointee.start_time) / Double(AV_TIME_BASE) : 0
    }
    func markTimestampSeekUnreliable() { accessLock.withLock { timestampSeekUnreliable = true } }
    func defaultSeekReferenceStreamIndex() -> Int32 { accessLock.withLock { formatContext.map { av_find_default_stream_index($0) } ?? -1 } }
    func sideReaderSeekAnchor(among candidates: some Sequence<Int32>, forSeconds seconds: Double,
                              landingWindowSeconds: Double = AetherEngine.subtitleDrainBackscanSeconds) -> Int32 {
        accessLock.withLock {
            guard let ctx = formatContext else { return -1 }
            var unindexed: Int32?, anyIndexed = false, earliest: (index: Int32, landing: Double)?
            for index in candidates.sorted() {
                guard index >= 0, index < Int32(ctx.pointee.nb_streams), let s = ctx.pointee.streams[Int(index)] else { continue }
                let count = avformat_index_get_entries_count(s)
                guard count > 0 else { if unindexed == nil { unindexed = index }; continue }
                anyIndexed = true
                let tb = s.pointee.time_base
                guard let target = Self.ticks(forSeconds: seconds, timeBase: tb) else { continue }
                let found = av_index_search_timestamp(s, target, AVSEEK_FLAG_BACKWARD)
                guard found >= 0, found < count - 1, let entry = avformat_index_get_entry(s, found) else { continue }
                let landing = Double(entry.pointee.timestamp) * Double(tb.num) / Double(tb.den)
                if seconds - landing <= landingWindowSeconds, earliest.map({ landing < $0.landing }) ?? true { earliest = (index, landing) }
            }
            return earliest?.index ?? (anyIndexed ? -1 : (unindexed ?? -1))
        }
    }
    @discardableResult
    func seekBounded(to seconds: Double, anchorStreamIndex: Int32 = -1, timeout: TimeInterval) -> Bool {
        timeSeekableReader?.wakeForReposition()
        return accessLock.withLock {
            guard let ctx = formatContext, probeControl?.isStopped != true, !isCloseRequested else { return false }
            var anchor: Int32 = -1, timeBase = Self.avTimeBase
            if anchorStreamIndex >= 0, anchorStreamIndex < Int32(ctx.pointee.nb_streams),
               let tb = ctx.pointee.streams[Int(anchorStreamIndex)]?.pointee.time_base, tb.num > 0, tb.den > 0 {
                anchor = anchorStreamIndex; timeBase = tb
            }
            guard let ts = Self.ticks(forSeconds: seconds, timeBase: timeBase) else { return false }
            noteCompositionRepairSeekLocked()
            if let reader = timeSeekableReader { return repositionTimeSeekableLocked(reader, ctx: ctx, seconds: seconds, streamIndex: anchorStreamIndex) }
            guard beginByteSpaceRepositionLocked(ctx) else { return false }
            avioProvider?.beginReadDeadline(secondsFromNow: timeout); defer { avioProvider?.endReadDeadline() }
            if seekByDiscMapsLocked(ctx, sourceSeconds: seconds) {
                let ok = !(avioProvider?.readDeadlineFired ?? false) && probeControl?.isStopped != true
                clearLatchedReadStateLocked(ctx); return ok
            }
            let ret = avformat_seek_file(ctx, anchor, Int64.min, ts, Int64.max, 0)
            finishByteSpaceRepositionLocked(ctx)
            let capped = avioProvider?.readDeadlineFired ?? false, stopped = probeControl?.isStopped == true
            EngineLog.emitLazy("[DemuxReposition] flags=\((ret < 0 ? 1 : 0) | (capped ? 2 : 0) | (stopped ? 4 : 0))", category: .swPlayback)
            return ret >= 0 && !capped && !stopped
        }
    }

    enum RepositionOutcome: Sendable, Equatable { case landed, stalled, superseded }
    func seekBounded(to seconds: Double, anchorStreamIndex: Int32 = -1, timeout: TimeInterval,
                     on queue: DispatchQueue, isSuperseded: (@Sendable () -> Bool)? = nil) async -> RepositionOutcome {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard isSuperseded?() != true else { cont.resume(returning: .superseded); return }
                cont.resume(returning: seekBounded(to: seconds, anchorStreamIndex: anchorStreamIndex, timeout: timeout) ? .landed : .stalled)
            }
        }
    }
    @discardableResult
    func seekByteEstimate(to seconds: Double, knownDuration: Double, timeout: TimeInterval = 8.0) -> Bool {
        guard !isCloseRequested else { return false }
        let origin = resolvedSourceStartOrigin
        guard let size = accessLock.withLock({ avioProvider?.resolvedByteSize }),
              var byteTarget = Self.byteEstimateTarget(fileSize: size, duration: knownDuration, target: seconds, startOrigin: origin) else { return false }
        avioProvider?.beginReadDeadline(secondsFromNow: timeout); defer { avioProvider?.endReadDeadline() }
        var attempt = 0, landedLog = "unverified"
        probing: while true {
            guard byteSeek(to: byteTarget) else { return false }
            guard avioProvider?.readDeadlineFired != true else { break }
            let landed: Double
            switch probeLandedSeconds() {
            case .landed(let p): landed = p
            case .unresolved: break probing
            case .readFailed: guard avioProvider?.readDeadlineFired == true else { return false }; break probing
            }
            landedLog = String(format: "%.2f", landed) + "s"
            switch Self.byteEstimateCorrection(landed: landed, target: seconds, startOrigin: origin, duration: knownDuration,
                                               fileSize: size, currentByte: byteTarget, attempt: attempt) {
            case .accept:
                _ = byteSeek(to: byteTarget)
                EngineLog.emitLazy("[Demuxer] byte-estimate landed \(landedLog) for \(String(format: "%.2f", seconds))s (origin \(String(format: "%.2f", origin))s, \(attempt) correction(s))", category: .demux)
                return true
            case .probe(let next): byteTarget = next; attempt += 1
            }
        }
        EngineLog.emitLazy("[Demuxer] byte-estimate accepted \(landedLog) for \(String(format: "%.2f", seconds))s (\(attempt) correction(s))", category: .demux)
        return byteSeek(to: byteTarget)
    }
    nonisolated static func byteEstimateTarget(fileSize: Int64, duration: Double, target: Double,
                                               startOrigin: Double = 0, earlyBiasSeconds: Double = 12.0) -> Int64? {
        guard fileSize > 0, duration > 0, target >= 0 else { return nil }
        return clampedByteOffset(Double(fileSize) * min(1.0, max(0.0, (target - startOrigin - earlyBiasSeconds) / duration)), fileSize: fileSize)
    }
    nonisolated static func clampedByteOffset(_ raw: Double, fileSize: Int64) -> Int64 {
        raw <= 0 ? 0 : (raw >= Double(fileSize) ? fileSize : Int64(raw))
    }

    enum ByteProbeDecision: Equatable { case accept, probe(Int64) }
    nonisolated static let byteEstimateMaxCorrections = 2
    nonisolated static let byteEstimateAcceptEarlyWindowSeconds = 180.0
    nonisolated static func byteEstimateCorrection(
        landed: Double, target: Double, startOrigin: Double, duration: Double,
        fileSize: Int64, currentByte: Int64, attempt: Int, earlyBiasSeconds: Double = 12.0
    ) -> ByteProbeDecision {
        guard attempt < byteEstimateMaxCorrections, fileSize > 0, currentByte > 0 else { return .accept }
        let landedRel = landed - startOrigin, targetRel = target - startOrigin - earlyBiasSeconds
        guard landedRel > 1.0, targetRel > 0, landed > target || landed < target - byteEstimateAcceptEarlyWindowSeconds else { return .accept }
        let corrected = clampedByteOffset(Double(currentByte) * (targetRel / landedRel), fileSize: fileSize)
        return corrected == currentByte ? .accept : .probe(corrected)
    }
    nonisolated static func sourceStartOrigin(formatStartUs: Int64, videoStreamStart: Int64, videoTimeBaseNum: Int32, videoTimeBaseDen: Int32) -> Double {
        if formatStartUs != Int64.min, formatStartUs >= 0 { return Double(formatStartUs) / 1_000_000 }
        if videoStreamStart != Int64.min, videoStreamStart >= 0, videoTimeBaseNum > 0, videoTimeBaseDen > 0 {
            return Double(videoStreamStart) * Double(videoTimeBaseNum) / Double(videoTimeBaseDen)
        }
        return 0
    }
    var resolvedSourceStartOrigin: Double { accessLock.withLock { formatContext.map { sourceStartOriginLocked($0) } ?? 0 } }
    private func sourceStartOriginLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        var vStart = Int64.min, tbNum: Int32 = 0, tbDen: Int32 = 0
        let vIdx = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        if vIdx >= 0, vIdx < Int32(ctx.pointee.nb_streams), let st = ctx.pointee.streams[Int(vIdx)] {
            vStart = st.pointee.start_time; tbNum = st.pointee.time_base.num; tbDen = st.pointee.time_base.den
        }
        return Self.sourceStartOrigin(formatStartUs: ctx.pointee.start_time, videoStreamStart: vStart, videoTimeBaseNum: tbNum, videoTimeBaseDen: tbDen)
    }
    private func seekByDiscTableLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        guard let table = discSeekTable, let hit = table.keyframe(forSourceSeconds: seconds, base0Sec: clipBase0Sec),
              avformat_seek_file(ctx, -1, hit.offset, hit.offset, hit.offset, AVSEEK_FLAG_BYTE) >= 0 else { return false }
        EngineLog.emitLazy("[Demuxer] EP map seek: source=\(String(format: "%.3f", seconds))s -> clip \(hit.clip) keyframe \(String(format: "%.3f", hit.keyframeSec))s, byte \(hit.offset)", category: .demux)
        avformat_flush(ctx); resetSubpictureAssembly(); lastReadClipIdx = -1; return true
    }
    private func seekByDVDTimeMapLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        guard let map = dvdTimeMap, clipBase0Sec.isFinite else { return false }
        let titleSec = max(0, seconds - clipBase0Sec), offset = map.byteOffset(forTitleSeconds: titleSec)
        guard avformat_seek_file(ctx, -1, offset, offset, offset, AVSEEK_FLAG_BYTE) >= 0 else { return false }
        EngineLog.emitLazy("[Demuxer] DVD time map seek: title=\(String(format: "%.3f", titleSec))s -> byte \(offset)", category: .demux)
        avformat_flush(ctx); resetSubpictureAssembly(); lastReadClipIdx = -1; return true
    }
    private func adoptDVDNav(_ pkt: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard let ctx = formatContext, let st = ctx.pointee.streams[Int(pkt.pointee.stream_index)],
              st.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_DVD_NAV else { return false }
        guard let data = pkt.pointee.data, pkt.pointee.size > 0,
              let cellBase = Self.dvdCellBaseSeconds(pci: UnsafeBufferPointer(start: data, count: Int(pkt.pointee.size))) else { return true }
        let idx = ClipSpan.index(forPos: pkt.pointee.pos, in: clipTimeline, fallback: lastClipIndex)
        if idx == 0 { if clipBase0Sec.isNaN { clipBase0Sec = cellBase }; return true }
        guard clipBase0Sec.isFinite, idx < clipResolvedShiftSec.count else { return true }
        let shift = ClipFold.offsetSeconds(observedBaseSec: cellBase, base0Sec: clipBase0Sec, cumulativeBeforeSec: clipTimeline[idx].cumulativeBeforeSec)
        if !clipResolvedShiftSec[idx].isFinite || abs(clipResolvedShiftSec[idx] - shift) > 0.05 {
            clipResolvedShiftSec[idx] = shift
            EngineLog.emitLazy("[Demuxer] DVD cell \(idx): base=\(String(format: "%.3f", cellBase))s -> shift \(String(format: "%.3f", shift))s", category: .demux)
        }
        return true
    }
    static func dvdCellBaseSeconds(pci data: UnsafeBufferPointer<UInt8>) -> Double? {
        guard data.count >= 0x1D, data[0] == 0x00 else { return nil }
        let startPTS = (UInt32(data[0x0D]) << 24) | (UInt32(data[0x0E]) << 16) | (UInt32(data[0x0F]) << 8) | UInt32(data[0x10])
        func bcd(_ b: UInt8) -> Double { Double(Int(b >> 4) * 10 + Int(b & 0x0F)) }
        let f = data[0x1C], fps: Double = (f >> 6) == 1 ? 25 : ((f >> 6) == 3 ? 30000.0 / 1001.0 : 0)
        return Double(startPTS) / 90000 - (bcd(data[0x19]) * 3600 + bcd(data[0x1A]) * 60 + bcd(data[0x1B]) + (fps > 0 ? bcd(f & 0x3F) / fps : 0))
    }
    private func byteSeek(to byteTarget: Int64) -> Bool {
        accessLock.withLock {
            guard let ctx = formatContext else { return false }
            noteCompositionRepairSeekLocked()
            guard beginByteSpaceRepositionLocked(ctx) else { return false }
            let ret = avformat_seek_file(ctx, -1, Int64.min, byteTarget, Int64.max, AVSEEK_FLAG_BYTE)
            finishByteSpaceRepositionLocked(ctx); return ret >= 0
        }
    }
    private enum LandingProbe { case landed(Double), unresolved, readFailed }
    private func probeLandedSeconds() -> LandingProbe {
        let vIdx: Int32 = accessLock.withLock { formatContext.map { max(-1, av_find_best_stream($0, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)) } ?? -1 }
        let restore: Bool = accessLock.withLock {
            guard let ctx = formatContext, vIdx >= 0, vIdx < Int32(ctx.pointee.nb_streams),
                  let st = ctx.pointee.streams[Int(vIdx)], st.pointee.discard == AVDISCARD_ALL else { return false }
            st.pointee.discard = AVDISCARD_DEFAULT; return true
        }
        defer {
            if restore { accessLock.withLock { if let ctx = formatContext, vIdx >= 0, vIdx < Int32(ctx.pointee.nb_streams) { ctx.pointee.streams[Int(vIdx)]?.pointee.discard = AVDISCARD_ALL } } }
        }
        for _ in 0..<128 {
            let read: UnsafeMutablePointer<AVPacket>?
            do { read = try readPacket() } catch { return .readFailed }
            guard let pkt = read else { return .unresolved }
            var owned: UnsafeMutablePointer<AVPacket>? = pkt; defer { trackedPacketFree(&owned) }
            let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            guard ts != Int64.min else { continue }
            if let sec = accessLock.withLock({ () -> Double? in
                guard let ctx = formatContext, pkt.pointee.stream_index >= 0, pkt.pointee.stream_index < Int32(ctx.pointee.nb_streams),
                      let tb = ctx.pointee.streams[Int(pkt.pointee.stream_index)]?.pointee.time_base, tb.num > 0, tb.den > 0 else { return nil }
                return Double(ts) * Double(tb.num) / Double(tb.den)
            }) { return .landed(sec) }
        }
        return .unresolved
    }

    // MARK: - Deadlines, Budgets & Teardown

    func beginReadDeadline(secondsFromNow seconds: TimeInterval) { avioProvider?.beginReadDeadline(secondsFromNow: seconds) }
    func endReadDeadline() { avioProvider?.endReadDeadline() }
    func markClosed() {
        interrupt.requestClose()
        closeRequestLock.withLock { () -> AVIOProvider? in closeRequested = true; return avioProvider }?.markClosed()
        cancelOwnedSourceReader()
    }
    var probeControl: ProbeControl? { get { interrupt.probeControl } set { interrupt.probeControl = newValue } }
    func beginInputByteBudget(_ bytes: Int64) {
        accessLock.withLock {
            if let provider = avioProvider { provider.beginReadByteBudget(bytes) }
            else if let pb = formatContext?.pointee.pb { interrupt.armInputCeiling(pb: pb, bytes: bytes) }
        }
    }
    func endInputByteBudget() { accessLock.withLock { avioProvider?.endReadByteBudget(); interrupt.disarmInputCeiling() } }
    var inputByteBudgetExhausted: Bool { accessLock.withLock { (avioProvider?.readByteBudgetExhausted ?? false) || interrupt.inputCeilingHit } }
    func close() {
        interrupt.requestClose(); avioProvider?.markClosed()
        let hadCtx: Bool = accessLock.withLock {
            interrupt.disarmInputCeiling()
            streamTableLock.withLock { streamTable = []; trackSnapshot = TrackSnapshot(); while streamUsers > 0 { streamTableLock.wait() } }
            dropPeekedPacketsLocked(); dropHeldDolbyVisionBaseLocked()
            doviLayers = nil; doviJoinsEnhancement = false; doviOriginalBaseExtradata = nil; foldsBluRayDolbyVisionLayers = false
            let had = formatContext != nil
            if formatContext != nil { avformat_close_input(&formatContext) }
            formatContext = nil; compositionRepair = nil; compositionRepairEvaluated = false; keepsUnnamedDataDiscarded = false
            refreshStreamTableLocked(); return had
        }
        let providerToClose = avioProvider; avioProvider = nil
        providerToClose?.close(); releaseOwnedSourceReader()
        if hadCtx || providerToClose != nil { onResourceTeardownForTesting?(Thread.isMainThread) }
    }
    deinit { close() }
}

// MARK: - DemuxerError

enum DemuxerError: Error, CustomNSError, CustomStringConvertible, LocalizedError {
    case openFailed(code: Int32), streamInfoFailed(code: Int32), readFailed(code: Int32), encryptedWithoutKey, decryptionFailed
    static var errorDomain: String { "AetherEngine.DemuxerError" }
    static let ffmpegErrorCodeKey = "AetherFFmpegErrorCode"
    var errorUserInfo: [String: Any] {
        switch self {
        case .openFailed(let c), .streamInfoFailed(let c), .readFailed(let c): [NSLocalizedDescriptionKey: description, Self.ffmpegErrorCodeKey: Int(c)]
        case .encryptedWithoutKey, .decryptionFailed: [NSLocalizedDescriptionKey: description]
        }
    }
    var errorCode: Int {
        switch self { case .openFailed: 0; case .streamInfoFailed: 1; case .readFailed: 2; case .encryptedWithoutKey: 3; case .decryptionFailed: 4 }
    }
    static func preservedFFmpegCode(in error: Error?) -> Int? {
        var next = error as NSError?
        for _ in 0..<6 {
            guard let cur = next else { break }
            if cur.domain == errorDomain, let code = cur.userInfo[ffmpegErrorCodeKey] as? Int, code < 0, Int32(exactly: code) != nil { return code }
            next = cur.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }
    var description: String {
        switch self {
        case .openFailed(let c): "Demuxer: open failed (\(FFmpegErr.text(for: c)))"
        case .streamInfoFailed(let c): "Demuxer: stream info failed (\(FFmpegErr.text(for: c)))"
        case .readFailed(let c): "Demuxer: read failed (\(FFmpegErr.text(for: c)))"
        case .encryptedWithoutKey: "Demuxer: the source is encrypted and no decryption key was given"
        case .decryptionFailed: "Demuxer: the decryption key does not decrypt the source"
        }
    }
    var errorDescription: String? { description }
}

// MARK: - Interrupt Callback, MPEG-TS Header Wait & ProbeReport

private final class DemuxInterrupt: @unchecked Sendable {
    var probeControl: ProbeControl?
    private var pb: UnsafeMutablePointer<AVIOContext>?, ceiling: Int64 = .max
    private(set) var inputCeilingHit = false
    private let closeRequested = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private var headerWaitContext: UnsafeMutablePointer<AVFormatContext>?, headerWaitIsMPEGTS = false
    private var headerWaitStart: UInt64 = 0, headerWaitCounted: UInt64 = 0, headerWaitLastProgress: UInt64 = 0
    private var headerWaitBytes: Int64?, headerWaitReleasedAfter: UInt64?
    func requestClose() { let now = DispatchTime.now().uptimeNanoseconds; closeRequested.withLock { if $0 == nil { $0 = now } } }
    var isCloseRequested: Bool { closeRequested.withLock { $0 != nil } }
    var closeRequestedAt: UInt64? { closeRequested.withLock { $0 } }
    func armHeaderWait(_ ctx: UnsafeMutablePointer<AVFormatContext>, startedAt: UInt64) {
        headerWaitContext = ctx; headerWaitIsMPEGTS = Demuxer.isMPEGTS(ctx); headerWaitStart = startedAt
        headerWaitCounted = 0; headerWaitLastProgress = startedAt
        headerWaitBytes = ctx.pointee.pb?.pointee.bytes_read; headerWaitReleasedAfter = nil
    }
    func disarmHeaderWait() -> UInt64? { headerWaitContext = nil; defer { headerWaitReleasedAfter = nil }; return headerWaitReleasedAfter }
    private func releaseHeaderWaitIfDue() {
        guard let ctx = headerWaitContext, headerWaitReleasedAfter == nil, (ctx.pointee.ctx_flags & AVFMTCTX_NOHEADER) != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds, bytes = ctx.pointee.pb?.pointee.bytes_read
        if bytes == nil || bytes != headerWaitBytes {
            headerWaitCounted = TransportStreamHeaderWait.counted(headerWaitCounted, gap: now &- min(now, headerWaitLastProgress))
            headerWaitLastProgress = now; headerWaitBytes = bytes
        }
        let streamCount = Int(ctx.pointee.nb_streams)
        let programs = (0..<Int(ctx.pointee.nb_programs)).lazy.compactMap { ctx.pointee.programs[$0] }.map { p -> TransportStreamHeaderWait.Program in
            let idxs = p.pointee.stream_index, n = idxs == nil ? 0 : Int(p.pointee.nb_stream_indexes)
            let types = (0..<n).lazy.compactMap { k -> AVMediaType? in
                guard let idx = idxs.map({ Int($0[k]) }), idx < streamCount else { return nil }
                return ctx.pointee.streams[idx]?.pointee.codecpar?.pointee.codec_type
            }
            return TransportStreamHeaderWait.Program(pmtVersion: p.pointee.pmt_version, audioVideoStreams: TransportStreamHeaderWait.audioVideoCount(of: types))
        }
        guard TransportStreamHeaderWait.shouldRelease(isMPEGTS: headerWaitIsMPEGTS, noHeader: true,
                                                      elapsedNanoseconds: headerWaitCounted, programs: programs) else { return }
        ctx.pointee.ctx_flags &= ~AVFMTCTX_NOHEADER
        headerWaitReleasedAfter = now &- min(now, headerWaitStart)
    }
    func armInputCeiling(pb: UnsafeMutablePointer<AVIOContext>, bytes: Int64) {
        self.pb = pb
        let (sum, ov) = pb.pointee.bytes_read.addingReportingOverflow(max(0, bytes))
        ceiling = ov ? .max : sum; inputCeilingHit = false
    }
    func disarmInputCeiling() { pb = nil; ceiling = .max }
    func shouldInterrupt() -> Bool {
        if isCloseRequested || probeControl?.isStopped == true { return true }
        if let pb, pb.pointee.bytes_read >= ceiling { inputCeilingHit = true; return true }
        releaseHeaderWaitIfDue(); return false
    }
}

/// Releases MPEG-TS `AVFMTCTX_NOHEADER` after 2.5s of data delivery when another program already has audio/video.
enum TransportStreamHeaderWait {
    static let releaseAfterNanoseconds: UInt64 = 2_500_000_000
    static let maxCountedGapNanoseconds: UInt64 = 500_000_000
    struct Program: Equatable, Sendable { let pmtVersion: Int32; let audioVideoStreams: Int }
    static func counted(_ counted: UInt64, gap: UInt64) -> UInt64 { counted &+ min(gap, maxCountedGapNanoseconds) }
    static func audioVideoCount<Types: Sequence>(of types: Types) -> Int where Types.Element == AVMediaType {
        types.reduce(0) { $0 + ($1 == AVMEDIA_TYPE_AUDIO || $1 == AVMEDIA_TYPE_VIDEO ? 1 : 0) }
    }
    static func shouldRelease<Programs: Sequence>(isMPEGTS: Bool, noHeader: Bool, elapsedNanoseconds: UInt64, programs: Programs) -> Bool where Programs.Element == Program {
        guard isMPEGTS, noHeader, elapsedNanoseconds >= releaseAfterNanoseconds else { return false }
        var missing = false, ready = false
        for p in programs {
            if p.pmtVersion == -1 { missing = true } else if p.audioVideoStreams > 0 { ready = true }
            if missing && ready { return true }
        }
        return false
    }
}

/// Summary of how `avformat_find_stream_info` ended (AE#1118).
struct ProbeReport: Equatable, Sendable {
    enum Stop: String, Sendable { case resolved, probesize, analyzeduration, eof, readError = "read-error", stopped, interrupted }
    let stop: Stop, unresolved: Int, programs: Int, pmtMissing: Int
    let headerWaitReleasedAfter: UInt64?, probeBytes: Int64, closeToReturn: UInt64?
    var attachmentsParked = 0
    var logFields: String {
        func ms(_ ns: UInt64) -> String { "\(ns / 1_000_000)ms" }
        return "probe stop=\(stop.rawValue), unresolved=\(unresolved), programs=\(programs), pmtMissing=\(pmtMissing), "
            + "headerWait=\(headerWaitReleasedAfter.map { "released@\(ms($0))" } ?? "-"), probeBytes=\(probeBytes), "
            + "closeToReturn=\(closeToReturn.map(ms) ?? "-"), attachmentsParked=\(attachmentsParked)"
    }
    static func stop(closeRequested: Bool, interrupted: Bool, readError: Bool, eofReached: Bool,
                     noHeader: Bool, unresolved: Int, probeBytes: Int64, probesize: Int64) -> Stop {
        if closeRequested { return .stopped }
        if interrupted { return .interrupted }
        if readError { return .readError }
        if eofReached { return .eof }
        if !noHeader && unresolved == 0 { return .resolved }
        return probeBytes >= probesize ? .probesize : .analyzeduration
    }
    static func isUnresolved(codecType: AVMediaType, width: Int32, format: Int32, hasDecoder: Bool, sampleRate: Int32, channels: Int32) -> Bool {
        switch codecType {
        case AVMEDIA_TYPE_VIDEO: width <= 0 || (hasDecoder && format == AV_PIX_FMT_NONE.rawValue)
        case AVMEDIA_TYPE_AUDIO: sampleRate <= 0 || channels <= 0
        default: false
        }
    }
}
