// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

private struct FrameSideData: Sendable { let hdr10Data: Data?; let metadata: FrameSideDataRing.DisplayMetadataPayload }

/// Composer interface for `DualLayerVideoDecoder`, splitting GPU slot wait from encode-and-commit.
protocol FelComposing: Sendable {
    func composeAsync(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer, params: DoviMetalParams, frameIndex: UInt32, completion: @escaping @Sendable (CVPixelBuffer?) -> Void)
    func composeAsyncWithAcquiredSlot(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer, params: DoviMetalParams, frameIndex: UInt32, completion: @escaping @Sendable (CVPixelBuffer?) -> Void)
    func acquireSlot()
    func acquireSlot(timeout: DispatchTime) -> Bool
    func releaseSlot()
    func flush()
    func releaseOutputPool()
    func flushTextureCache()
    func takePeakSlotsInUse() -> Int
    var allocatedPoolBuffers: Int { get }
    var meanGPUTimeMs: Double? { get }
    func canComposeInPlace(baseBuffer: CVPixelBuffer, params: DoviMetalParams) -> Bool
    func composeInPlaceAsyncWithAcquiredSlot(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer, params: DoviMetalParams, frameIndex: UInt32, completion: @escaping @Sendable (DoviFelComposer.InPlaceResult) -> Void)
    var inPlaceComposedFrames: Int { get }
}

extension FelComposing {
    func canComposeInPlace(baseBuffer: CVPixelBuffer, params: DoviMetalParams) -> Bool { false }
    func composeInPlaceAsyncWithAcquiredSlot(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer, params: DoviMetalParams, frameIndex: UInt32, completion: @escaping @Sendable (DoviFelComposer.InPlaceResult) -> Void) { releaseSlot(); completion(.baseIntact) }
    var inPlaceComposedFrames: Int { 0 }
    func releaseOutputPool() {}
    func flushTextureCache() {}
    func takePeakSlotsInUse() -> Int { 0 }
    var allocatedPoolBuffers: Int { 0 }
    var meanGPUTimeMs: Double? { nil }
}
extension DoviFelComposer: FelComposing {}

/// Single-layer VideoToolbox decoder interface used by `DualLayerVideoDecoder`.
protocol SingleLayerVideoDecoder: VideoDecodingPipeline {
    func open(parameterSets: [[UInt8]], timeBase: AVRational, onFrame: @escaping DecodedFrameHandler) throws
    func adoptFeedEpoch(_ epoch: UInt64)
    func flushKeepingEpoch()
}
extension SingleLayerVideoDecoder {
    func adoptFeedEpoch(_ epoch: UInt64) {}
    func flushKeepingEpoch() { flush() }
}
extension HardwareVideoDecoder: SingleLayerVideoDecoder {}
extension DualLayerVideoDecoder: VideoSessionRebuilding {}

/// Coordinates dual VideoToolbox HEVC decoders (BL + EL) and GPU FEL composition via `DoviFelComposer`.
/// Lock order: `lifecycleLock` -> `lock` -> `composeResultCondition` / `composeBacklog` (both leaves).
final class DualLayerVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {
    static let maxLayerSkewFrames = 3, deadlineMarginFrames = DoviFelComposer.maxFramesInFlight
    static let maxDeadlineHoldFrames = DoviFelComposer.maxFramesInFlight + maxLayerSkewFrames + 1
    static let maxEnhancementLayerQueueFrames = 10, settledKeyMemory = 64, maxBorrowedParamsRun = 3
    static let maxComposesAwaitingSlot = DoviFelComposer.maxFramesInFlight, composeStallSlices = 4
    static let maxComposeStallBypassFrames = 600, maxComposeStallEpisodes = 3, composeHealthyFramesToResetStalls = 240
    static let deadlineMarginFloor: Double = 0.1, enhancementGraceFloor: Double = 0.015
    static let enhancementGraceCap: Double = 0.05, heldClockWallBound: Double = 2
    static let defaultComposeStallTimeout: TimeInterval = 2, minSweepDelay: TimeInterval = 0.002, maxSweepDelay: TimeInterval = 0.25
    static let summaryIntervalSeconds: TimeInterval = 1.0, totalsLogIntervalSeconds: TimeInterval = 10.0, endOfStreamComposeWait: TimeInterval = 0.5

    struct RenderClockSample: Sendable { var seconds: Double, running: Bool, prerolling: Bool = false, rate: Double = 1 }
    private struct SummaryCounters {
        var bypassNoELInAU = 0, bypassDeadline = 0, bypassHeldWall = 0, bypassBackstop = 0
        var bypassNoELDecoder = 0, bypassEndOfStream = 0, bypassNoRPU = 0
        var dropStaleEL = 0, prunedEL = 0, borrowedParams = 0, maxObservedSkew = 0
    }
    private struct ComposeCounters { var composed = 0, failures = 0, inPlaceDropped = 0, bypassStalled = 0, mappingFallback = 0, bypassQueueWaitMaxMs = 0.0 }
    private struct SessionTotals {
        var composed = 0, bypassDeadline = 0, bypassHeldWall = 0, bypassBackstop = 0, lastLogTimestamp: TimeInterval? = nil, lastLoggedSum = 0
        var sum: Int { composed + bypassDeadline + bypassHeldWall + bypassBackstop }
    }
    private struct WaitingBaseFrame {
        let buffer: CVPixelBuffer, pts: CMTime, ticket: UInt64, seq: UInt64, side: FrameSideData
        var deadline: Double
        let arrivedAt: TimeInterval
    }
    private struct ComposeRequest: @unchecked Sendable {
        let ticket: UInt64, epoch: UInt64, key: Int64, base: CVPixelBuffer, enhancement: CVPixelBuffer
        let params: DoviMetalParams, frameIndex: UInt32, pts: CMTime, hdr10Data: Data?
        let metadata: FrameSideDataRing.DisplayMetadataPayload, arrived: String, composesIntoBase: Bool
    }
    private struct BypassRequest: @unchecked Sendable {
        let ticket: UInt64, epoch: UInt64, key: Int64, buffer: CVPixelBuffer, pts: CMTime, hdr10Data: Data?
        let metadata: FrameSideDataRing.DisplayMetadataPayload, reason: String
    }
    private struct LastGoodRPU {
        var params: DoviMetalParams? = nil, dmNAL: [UInt8]? = nil, baseLayerNAL: [UInt8]? = nil, rawRPU: [UInt8]? = nil, rawRPUIsFEL = false, borrowedRun = 0
    }
    private enum PairingOutcome { case queued, bypass(BypassRequest), compose(ComposeRequest) }
    private enum SlotOutcome { case acquired, retired, stalled }
    private enum ReleaseCause: String { case deadline = "no-el-deadline", heldWall = "no-el-held-wall", backstop = "no-el-backstop" }
    private struct ParameterSetCache {
        var vps: [UInt8]?, sps: [UInt8]?, pps: [UInt8]?
        var all: [[UInt8]]? { vps.flatMap { v in sps.flatMap { s in pps.map { [v, s, $0] } } } }
        mutating func fillMissing(from o: ParameterSetCache) { vps = vps ?? o.vps; sps = sps ?? o.sps; pps = pps ?? o.pps }
    }

    private let lifecycleLock = NSLock(), lock = NSRecursiveLock()
    private let composeResultCondition = NSCondition(), composeBacklog = NSCondition()
    private let composeQueue = DispatchQueue(label: "de.superuser404.dovi.compose", qos: .userInteractive)
    private static let deadlineSweepQueue = DispatchQueue(label: "aether.dovi.deadline-sweep", qos: .userInteractive)

    @inline(__always) private func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    @inline(__always) private func withResult<T>(_ body: () -> T) -> T { composeResultCondition.lock(); defer { composeResultCondition.unlock() }; return body() }
    @inline(__always) private func withBacklog<T>(_ body: () -> T) -> T { composeBacklog.lock(); defer { composeBacklog.unlock() }; return body() }

    var onFrame: DecodedFrameHandler? { get { orderedDelivery.currentOnFrame } set { orderedDelivery.setOnFrame(newValue) } }
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)? { get { sync { _onFirstHDR10PlusDetected } } set { sync { _onFirstHDR10PlusDetected = newValue } } }
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)? { get { sync { _onA53Captions } } set { sync { _onA53Captions = newValue } } }
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)? { get { sync { _onDecodedFormat } } set { sync { _onDecodedFormat = newValue } } }
    var onFatalDecodeError: (@Sendable (Error) -> Void)? { get { sync { _onFatalDecodeError } } set { sync { _onFatalDecodeError = newValue } } }
    var skipUntilPTS: CMTime? {
        get { sync { _skipUntilPTS } }
        set { let (p, e) = sync { _skipUntilPTS = newValue; return (primaryDecoder, enhancementDecoder) }; p.skipUntilPTS = newValue; e?.skipUntilPTS = newValue }
    }
    var onSessionLost: (@Sendable () -> Void)? {
        get { sync { _onSessionLost } }
        set {
            let (p, e) = sync { _onSessionLost = newValue; return (primaryDecoder, enhancementDecoder) }
            let h = subDecoderLossHandler(newValue)
            (p as? HardwareVideoDecoder)?.onSessionLost = h; (e as? HardwareVideoDecoder)?.onSessionLost = h
        }
    }
    var framesDecoded: UInt64 { primaryDecoder.framesDecoded }
    var fatalDecodeError: Error? { sync { primaryOpenFailure } }
    var enhancementDecoderOpenError: Error? { sync { enhancementOpenFailure } }
    var makeEnhancementDecoder: () -> any SingleLayerVideoDecoder = { let d = HardwareVideoDecoder(); d.useCustomBlockSource = true; return d }
    var uptimeProvider: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var summaryBorrowedParams: Int { sync { summary.borrowedParams } }
    var feedEpoch: UInt64 { sync { _feedEpoch } }
    var composeStallCount: Int { withResult { totalComposeStalls } }
    var composedFrameCount: Int { withResult { totalComposedFrames } }
    let composeStallTimeout: TimeInterval
    private var composeStallSlice: TimeInterval { composeStallTimeout / Double(Self.composeStallSlices) }

    private let primaryDecoder: any SingleLayerVideoDecoder
    private var enhancementDecoder: (any SingleLayerVideoDecoder)?
    private let composer: (any FelComposing)?
    private let orderedDelivery = OrderedDelivery(maxFramesInFlight: DoviFelComposer.maxFramesInFlight, maxLayerSkew: DualLayerVideoDecoder.maxLayerSkewFrames)

    // Guarded by `lock`.
    private var _onFirstHDR10PlusDetected: (@Sendable () -> Void)?, _onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    private var _onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?, _skipUntilPTS: CMTime?
    private var _onSessionLost: (@Sendable () -> Void)?, _onFatalDecodeError: (@Sendable (Error) -> Void)?
    private var declaredFormat: (color: ColorDescription, codecID: AVCodecID, profile: Int32)?, reportedPixelBufferType: OSType = 0
    private var sessionLossReported = false, composeCannotKeepUpWarned = false, timeBase = AVRational(num: 1, den: 90000), streamFrameRate: Double?
    private var isFEL = false, isMEL = false, streamClassified = false, frameIndex: UInt32 = 0, primaryDecoderInitialized = false
    private var primaryOpenFailure: Error?, enhancementOpenFailure: Error?, blPS = ParameterSetCache(), elPS = ParameterSetCache()
    private var sideDataRing = FrameSideDataRing(), pictureAlignment = DualLayerVideoDecoder.makeAlignment()
    private var blFrameQueue: [Int64: WaitingBaseFrame] = [:], elFrameQueue: [Int64: CVPixelBuffer] = [:]
    private var renderClock: (@Sendable () -> RenderClockSample?)?, deadlineFrameInterval: Double = 1.0 / 24
    private var blArrivalSeq: UInt64 = 0, settledBlKeys: [Int64] = [], elAbsentKeys: [Int64] = []
    private var deadlineSweepScheduled = false, sweepGeneration: UInt64 = 0, sweepFireUptime: TimeInterval = .infinity
    private var lastGood = LastGoodRPU(), summary = SummaryCounters(), lastSummaryTimestamp: TimeInterval = 0, totals = SessionTotals()
    private var _feedEpoch: UInt64 = 0, draining = false, isClosed = false, deliveryNextTicket: UInt64 = 0
    private var externalBaseLayerTimeBase: AVRational?, externalBaseLayerComposesInPlace = false

    // Guarded by `composeResultCondition` (leaf).
    private var composeStats = ComposeCounters(), totalComposedFrames = 0, totalComposeStalls = 0
    private var inPlaceOffAfterFault = false, loggedMappingFallback = false, composeRequestsStarted = 0, composeRequestsHandedOff = 0

    // Guarded by `composeBacklog` (leaf).
    private var composesAwaitingSlot = 0, composeBacklogEpoch: UInt64 = 0, composeStalled = false
    private var composeStallEpisodes = 0, composeHealthyRun = 0, composeStallEscalated = false, composeStallBypassRun = 0

    // MARK: - Init & Config

    init(composer: (any FelComposing)? = DoviFelComposer(),
         composeStallTimeout: TimeInterval = DualLayerVideoDecoder.defaultComposeStallTimeout) {
        precondition(composeStallTimeout > 0 && composeStallTimeout.isFinite, "composeStallTimeout must be a positive, finite number of seconds")
        self.composeStallTimeout = composeStallTimeout; self.composer = composer
        let primary = HardwareVideoDecoder()
        primary.useCustomBlockSource = true; primary.allowsInPlaceOutputMetadata = true
        self.primaryDecoder = primary
    }

    init(composer: (any FelComposing)?, primaryDecoder: any SingleLayerVideoDecoder,
         enhancementDecoder: (any SingleLayerVideoDecoder)?,
         composeStallTimeout: TimeInterval = DualLayerVideoDecoder.defaultComposeStallTimeout) {
        precondition(composeStallTimeout > 0 && composeStallTimeout.isFinite, "composeStallTimeout must be a positive, finite number of seconds")
        self.composeStallTimeout = composeStallTimeout; self.composer = composer
        self.primaryDecoder = primaryDecoder; self.enhancementDecoder = enhancementDecoder
        (primaryDecoder as? HardwareVideoDecoder)?.useCustomBlockSource = true
        (primaryDecoder as? HardwareVideoDecoder)?.allowsInPlaceOutputMetadata = true
        (enhancementDecoder as? HardwareVideoDecoder)?.useCustomBlockSource = true
    }

    static func makeAlignment() -> DualLayerPictureAlignment {
        var a = DualLayerPictureAlignment(); a.maxBackwardRestamp = maxLayerSkewFrames - 1; return a
    }

    static func canonicalKey(pts: CMTime) -> Int64 {
        pts.isNumeric ? pts.convertScale(90000, method: .roundHalfAwayFromZero).value : Int64.min
    }

    static func canonicalKey(rawPTS: Int64, timeBase: AVRational) -> Int64 {
        guard rawPTS != Int64.min else { return Int64.min }
        let (v, o) = rawPTS.multipliedReportingOverflow(by: Int64(timeBase.num))
        return o ? Int64.min : canonicalKey(pts: CMTimeMake(value: v, timescale: max(timeBase.den, 1)))
    }

    func setRenderClock(_ clock: (@Sendable () -> RenderClockSample?)?, frameRate: Double?) {
        sync {
            renderClock = clock
            if let frameRate, frameRate.isFinite, frameRate > 0 { deadlineFrameInterval = 1 / frameRate }
        }
    }

    private var deadlineMargin: Double { max(Double(Self.deadlineMarginFrames) * deadlineFrameInterval, Self.deadlineMarginFloor) }
    private var enhancementGrace: Double { min(max(deadlineFrameInterval, Self.enhancementGraceFloor), Self.enhancementGraceCap) }
    private var composesIntoBaseBuffers: Bool { externalBaseLayerTimeBase == nil || externalBaseLayerComposesInPlace }
    private func graceFor(deadline: Double, clockSeconds: Double) -> Double { deadline <= clockSeconds ? 0 : enhancementGrace }

    private func subDecoderLossHandler(_ handler: (@Sendable () -> Void)?) -> (@Sendable () -> Void)? {
        guard handler != nil else { return nil }
        return { [weak self] in self?.reportSessionLost() }
    }

    private func reportSessionLost() {
        let handler: (@Sendable () -> Void)? = sync {
            guard !sessionLossReported else { return nil }
            sessionLossReported = true; return _onSessionLost
        }
        handler?()
    }

    private func reportDecodedFormat(_ buffer: CVPixelBuffer) {
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let info = sync { () -> ((@Sendable (DecodedVideoFormat) -> Void), (color: ColorDescription, codecID: AVCodecID, profile: Int32))? in
            guard let h = _onDecodedFormat, let d = declaredFormat, type != reportedPixelBufferType else { return nil }
            reportedPixelBufferType = type; return (h, d)
        }
        guard let (handler, declared) = info else { return }
        handler(DecodedVideoFormat(
            frame: VideoStreamFormat(pixelFormat: DecodedVideoFormat.libavPixelFormat(forPixelBufferType: type),
                                     declaredBitDepth: 0, color: declared.color, codecID: declared.codecID, profile: declared.profile),
            pixelBufferFormat: DecodedVideoFormat.fourCC(type)))
    }

    // MARK: - Open & External Base Layer

    func openExternalBaseLayer(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, frameRate: Double?,
                               composeInPlace: Bool = false, onFrame: @escaping DecodedFrameHandler) throws {
        try checkCanOpen()
        sync { declaredFormat = (ColorDescription(codecpar: codecpar), codecpar.pointee.codec_id, codecpar.pointee.profile) }
        installOnFrame(onFrame)
        sync {
            self.timeBase = timeBase; streamFrameRate = frameRate
            if let frameRate, frameRate.isFinite, frameRate > 0 { deadlineFrameInterval = 1 / frameRate }
            if codecpar.pointee.extradata_size > 23, let ed = codecpar.pointee.extradata, ed[0] == 1 {
                pictureAlignment.seedBaseParameterSets(parseHVCCParameterSets(ed, Int(codecpar.pointee.extradata_size)))
            }
            externalBaseLayerTimeBase = timeBase; externalBaseLayerComposesInPlace = composeInPlace
            primaryDecoderInitialized = true
        }
    }

    func submitBaseLayerFrame(_ buffer: CVPixelBuffer, pts: CMTime, hdr10Data: Data? = nil, epoch: UInt64? = nil) {
        if let epoch, sync({ epoch != _feedEpoch }) { return }
        handleBaseLayerFrame(baseBuffer: buffer, pts: pts, hdr10Data: hdr10Data)
    }

    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        try checkCanOpen()
        (primaryDecoder as? HardwareVideoDecoder)?.useCustomBlockSource = true
        if let codecpar = stream.pointee.codecpar {
            sync { declaredFormat = (ColorDescription(codecpar: codecpar), codecpar.pointee.codec_id, codecpar.pointee.profile) }
        }
        installOnFrame(onFrame)
        let hasHVCC: Bool = sync {
            timeBase = stream.pointee.time_base
            let avg = stream.pointee.avg_frame_rate
            streamFrameRate = avg.num > 0 && avg.den > 0 ? Double(avg.num) / Double(avg.den) : nil
            guard (stream.pointee.codecpar?.pointee.extradata_size ?? 0) > 23,
                  let par = stream.pointee.codecpar?.pointee, let ed = par.extradata, ed[0] == 1 else { return false }
            pictureAlignment.seedBaseParameterSets(parseHVCCParameterSets(ed, Int(par.extradata_size)))
            return true
        }
        if hasHVCC {
            try primaryDecoder.open(stream: stream) { [weak self] baseBuffer, pts, hdr10Data in
                self?.handleBaseLayerFrame(baseBuffer: baseBuffer, pts: pts, hdr10Data: hdr10Data)
            }
        }
        sync { primaryDecoderInitialized = hasHVCC }
    }

    private func checkCanOpen() throws {
        let (closed, hasComposer) = sync { (isClosed, composer != nil) }
        guard !closed else { throw VideoDecoderError.decoderClosed }
        guard hasComposer else {
            EngineLog.emitLazy("[DualLayerVideoDecoder] No composer available; FEL composition disabled", category: .swPlayback)
            throw VideoDecoderError.composerUnavailable
        }
    }

    private func installOnFrame(_ handler: @escaping DecodedFrameHandler) {
        self.onFrame = { [weak self] buffer, pts, extra in self?.reportDecodedFormat(buffer); handler(buffer, pts, extra) }
    }

    // MARK: - Decode Loop

    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64? = nil) {
        guard let (entryEpoch, primed, tb) = sync({ () -> (UInt64, Bool, AVRational)? in
            guard !isClosed, epoch == nil || epoch == _feedEpoch, primaryOpenFailure == nil else { return nil }
            return (_feedEpoch, primaryDecoderInitialized, timeBase)
        }) else { return }

        guard waitForComposeBacklog(entryEpoch: entryEpoch) else { return }
        if !primed { ensurePrimaryDecoder(from: packet) }
        guard let (skipEL, canCompose) = sync({ () -> (Bool, Bool)? in
            guard primaryDecoderInitialized else { return nil }
            return (isMEL, !isClosed && !isMEL && composer != nil)
        }) else { return }

        let ptsRaw = packet.pointee.pts, ptsKey = Self.canonicalKey(rawPTS: ptsRaw, timeBase: tb)
        let layers = DoviRpuConverter.separateDualLayers(packet, extractEL: !skipEL, useCustomBlockSource: true, extractParams: canCompose)
        applyStreamClassification(DoviRpuConverter.classifyStream(layers))

        let post: (engageEL: Bool, elPTS: Int64?, firstReorder: Bool)? = sync {
            guard !isClosed, _feedEpoch == entryEpoch else { return nil }
            if ptsKey != Int64.min {
                DoviDmPassthroughProbe.shared.noteSource(key: ptsKey, rpu: layers.rpuData)
                // Store raw RPU lazily; convert mapping-preserving RPU only on rare bypass/failure paths.
                recordSideData(key: ptsKey, params: layers.rpuParams, dmNAL: layers.convertedRpu,
                               rawRPU: layers.rpuData, rawRPUIsFEL: layers.isFEL,
                               usesPrevious: layers.usesPreviousMapping, disableResidual: layers.disableResidual)
            }
            let engageEL = isFEL && !isMEL && composer != nil
            guard engageEL, let data = packet.pointee.data else { return (engageEL, nil, false) }
            let wasReordered = pictureAlignment.reorderedUnits > 0
            let elPTS = pictureAlignment.enhancementPTS(data, Int(packet.pointee.size), framing: .lengthPrefixed(size: 4), pts: ptsRaw)
            let nowReordered = pictureAlignment.reorderedUnits > 0
            if nowReordered { elAbsentKeys.removeAll() }
            else if ptsKey != Int64.min, layers.elPacket == nil { noteEnhancementAbsent(key: ptsKey) }
            return (true, elPTS, nowReordered && !wasReordered)
        }
        guard let post else { var stale = layers.elPacket; trackedPacketFree(&stale); return }
        if let elPTS = post.elPTS { layers.elPacket?.pointee.pts = elPTS }
        if post.firstReorder {
            EngineLog.emitLazy("[DualLayerVideoDecoder] enhancement layer is reordered against the base layer; pairing by picture order", category: .swPlayback)
        }
        if let elPacket = layers.elPacket {
            if post.engageEL {
                ensureEnhancementDecoder(from: elPacket)
                let (el, closed) = sync { (enhancementDecoder, isClosed) }
                if !closed { el?.decode(packet: elPacket, epoch: epoch) }
            }
            var elOpt: UnsafeMutablePointer<AVPacket>? = elPacket
            trackedPacketFree(&elOpt)
        }
        guard sync({ !isClosed && externalBaseLayerTimeBase == nil }) else { return }
        primaryDecoder.decode(packet: packet, epoch: epoch)
    }

    private func applyStreamClassification(_ kind: DoviRpuConverter.StreamKind) {
        sync {
            guard !streamClassified else { return }
            switch kind {
            case .undetermined: return
            case .fel:
                isFEL = true; isMEL = false; streamClassified = true
                EngineLog.emitLazy("[DualLayerVideoDecoder] FEL stream detected; engaging enhancement decoder", category: .swPlayback)
            case .mel:
                isFEL = false; isMEL = true; streamClassified = true
                EngineLog.emitLazy("[DualLayerVideoDecoder] MEL stream detected; secondary decoder bypassed, routing Base Layer directly", category: .swPlayback)
            }
        }
    }

    private static func scanHEVCParameterSets(from packet: UnsafeMutablePointer<AVPacket>, into ps: inout ParameterSetCache) {
        guard let data = packet.pointee.data, packet.pointee.size > 4 else { return }
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), .lengthPrefixed(size: 4)) { nal, len in
            switch (nal[0] >> 1) & 0x3F {
            case 32: ps.vps = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            case 33: ps.sps = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            case 34: ps.pps = [UInt8](UnsafeBufferPointer(start: nal, count: len))
            default: break
            }
        }
    }

    private func ensurePrimaryDecoder(from packet: UnsafeMutablePointer<AVPacket>) {
        guard let (prev, tb) = sync({ () -> (ParameterSetCache, AVRational)? in
            (!primaryDecoderInitialized && !isClosed && primaryOpenFailure == nil) ? (blPS, timeBase) : nil
        }) else { return }
        var ps = prev
        Self.scanHEVCParameterSets(from: packet, into: &ps)
        guard let sets = ps.all else { sync { blPS.fillMissing(from: ps) }; return }
        do {
            try primaryDecoder.open(parameterSets: sets, timeBase: tb) { [weak self] b, pts, hdr10 in self?.handleBaseLayerFrame(baseBuffer: b, pts: pts, hdr10Data: hdr10) }
            let installed = sync { blPS = ps; guard !isClosed, !primaryDecoderInitialized else { return false }; primaryDecoderInitialized = true; return true }
            if installed { EngineLog.emitLazy("[DualLayerVideoDecoder] primary decoder initialized from in-band parameter sets", category: .swPlayback) }
            else { primaryDecoder.close() }
        } catch {
            let (first, handler) = sync { () -> (Bool, (@Sendable (Error) -> Void)?) in
                guard primaryOpenFailure == nil else { return (false, nil) }
                primaryOpenFailure = error; return (true, _onFatalDecodeError)
            }
            guard first else { return }
            EngineLog.emitLazy("[DualLayerVideoDecoder] failed to open the primary decoder from in-band parameter sets, no video will be produced: \(error)", category: .swPlayback)
            handler?(error)
        }
    }

    func ensureEnhancementDecoder(from packet: UnsafeMutablePointer<AVPacket>) {
        guard let (prev, skip, onLoss, tb) = sync({ () -> (ParameterSetCache, CMTime?, (@Sendable () -> Void)?, AVRational)? in
            (enhancementDecoder == nil && !isClosed && composer != nil && enhancementOpenFailure == nil) ? (elPS, _skipUntilPTS, _onSessionLost, timeBase) : nil
        }) else { return }
        var ps = prev
        Self.scanHEVCParameterSets(from: packet, into: &ps)
        guard let sets = ps.all else { sync { elPS.fillMissing(from: ps) }; return }
        let decoder = makeEnhancementDecoder()
        decoder.skipUntilPTS = skip
        (decoder as? HardwareVideoDecoder)?.onSessionLost = subDecoderLossHandler(onLoss)
        do {
            try decoder.open(parameterSets: sets, timeBase: tb) { [weak self] b, pts, _ in self?.handleEnhancementLayerFrame(elBuffer: b, pts: pts) }
            let installed = sync { elPS = ps; guard enhancementDecoder == nil, !isClosed else { return false }; decoder.adoptFeedEpoch(_feedEpoch); enhancementDecoder = decoder; return true }
            if installed { EngineLog.emitLazy("[DualLayerVideoDecoder] secondary decoder initialized for the enhancement layer", category: .swPlayback) }
            else { decoder.close() }
        } catch {
            let first = sync { elPS = ps; guard enhancementOpenFailure == nil else { return false }; enhancementOpenFailure = error; return true }
            if first { EngineLog.emitLazy("[DualLayerVideoDecoder] failed to initialize EL decoder, continuing with the base layer only: \(error)", category: .swPlayback) }
        }
    }

    // MARK: - Tickets, Lazy RPU & Compose Queue

    private func nextDeliveryTicket() -> UInt64 { defer { deliveryNextTicket &+= 1 }; return deliveryNextTicket }

    private func nextComposeFrameIndex(pts: CMTime) -> UInt32 {
        if externalBaseLayerTimeBase != nil, let rate = streamFrameRate, rate > 0, pts.isNumeric {
            frameIndex = UInt32(truncatingIfNeeded: Int64((pts.seconds * rate).rounded()))
        } else {
            frameIndex &+= 1
        }
        return frameIndex
    }

    private func resolveBaseLayerNAL(key: Int64, metadata: FrameSideDataRing.DisplayMetadataPayload) -> [UInt8]? {
        if let explicit = metadata.baseLayer { return explicit }
        if let raw = metadata.rawRPU, let converted = DoviRpuConverter.baseLayerRpu(fromRawRPU: raw, isFEL: metadata.rawRPUIsFEL) {
            return converted
        }
        if let fallback = metadata.composed {
            let shouldLog = withResult { () -> Bool in
                composeStats.mappingFallback += 1
                guard !loggedMappingFallback else { return false }
                loggedMappingFallback = true; return true
            }
            if shouldLog {
                EngineLog.emitLazy("[DualLayerVideoDecoder] no mapping-preserving RPU for key=\(key); a bypassed frame carries the composed one",
                               category: .swPlayback, level: .info)
            }
            return fallback
        }
        return nil
    }

    private func finishComposeRequest(bypassWaitMs: Double? = nil) {
        withResult {
            composeRequestsHandedOff += 1
            if let bypassWaitMs, bypassWaitMs > composeStats.bypassQueueWaitMaxMs { composeStats.bypassQueueWaitMaxMs = bypassWaitMs }
            if composeRequestsStarted == composeRequestsHandedOff { composeResultCondition.broadcast() }
        }
    }

    private func deliverBaseLayer(ticket: UInt64, epoch: UInt64, key: Int64, buffer: CVPixelBuffer,
                                  pts: CMTime, hdr10Data: Data?, metadata: FrameSideDataRing.DisplayMetadataPayload) {
        let dm = resolveBaseLayerNAL(key: key, metadata: metadata)
        orderedDelivery.fulfil(ticket: ticket, epoch: epoch, DeliveredFrame(buffer: SendableBuffer(value: buffer), pts: pts, hdr10Data: hdr10Data, dmNAL: dm))
    }

    private func fulfilBypass(_ req: BypassRequest) {
        withResult { composeRequestsStarted += 1 }
        let queuedAt = DispatchTime.now().uptimeNanoseconds
        composeQueue.async { [self] in
            let waitedMs = Double(DispatchTime.now().uptimeNanoseconds &- queuedAt) / 1_000_000
            deliverBaseLayer(ticket: req.ticket, epoch: req.epoch, key: req.key, buffer: req.buffer, pts: req.pts, hdr10Data: req.hdr10Data, metadata: req.metadata)
            finishComposeRequest(bypassWaitMs: waitedMs)
        }
    }

    private func runCompose(_ req: ComposeRequest) {
        guard let composer else {
            deliverBaseLayer(ticket: req.ticket, epoch: req.epoch, key: req.key, buffer: req.base, pts: req.pts, hdr10Data: req.hdr10Data, metadata: req.metadata)
            return
        }
        withResult { composeRequestsStarted += 1 }
        withBacklog { composesAwaitingSlot += 1 }
        composeQueue.async { [self] in composeOnQueue(req, composer: composer) }
    }

    private func isRetired(_ req: ComposeRequest) -> Bool { sync { req.epoch != _feedEpoch } }

    @discardableResult
    func waitForComposeBacklog(entryEpoch: UInt64) -> Bool {
        withBacklog {
            while composesAwaitingSlot >= Self.maxComposesAwaitingSlot, composeBacklogEpoch == entryEpoch {
                composeBacklog.wait()
            }
            return composeBacklogEpoch == entryEpoch
        }
    }

    private func leaveComposeBacklog() { withBacklog { composesAwaitingSlot -= 1; composeBacklog.broadcast() } }

    private func resetComposeBacklog(epoch: UInt64) -> Bool {
        withBacklog {
            composeBacklogEpoch = epoch
            let was = composeStalled; composeStalled = false; composeStallBypassRun = 0
            composeBacklog.broadcast(); return was
        }
    }

    private func enterStallMode(epoch: UInt64) -> Bool {
        guard let episodes = withBacklog({ () -> Int? in
            guard composeBacklogEpoch == epoch else { return nil }
            composeStalled = true; composeStallBypassRun = 0; composeStallEpisodes += 1; composeHealthyRun = 0
            return composeStallEpisodes
        }) else { return false }
        withResult { totalComposeStalls += 1 }
        if episodes > Self.maxComposeStallEpisodes {
            reportComposerStalled(reason: "\(episodes - 1) stalls without \(Self.composeHealthyFramesToResetStalls) healthy compositions between")
        } else {
            let ms = Int((composeStallTimeout * 1000).rounded())
            EngineLog.emitLazy("[DualLayerVideoDecoder] compose stalled: no GPU slot for \(Self.composeStallSlices) waits of \(ms / Self.composeStallSlices) ms; sending frames as the base layer until the GPU frees one",
                           category: .swPlayback)
        }
        return true
    }

    private func endStallModeOnProgress() {
        let (was, run) = withBacklog {
            let r = (composeStalled, composeStallBypassRun)
            composeStalled = false; composeStallBypassRun = 0; return r
        }
        if was { EngineLog.emitLazy("[DualLayerVideoDecoder] compose resumed after \(run) base-layer frames", category: .swPlayback) }
    }

    private func noteStalledBypass() {
        let run = withBacklog { composeStallBypassRun += 1; return composeStallBypassRun }
        withResult { composeStats.bypassStalled += 1 }
        if run >= Self.maxComposeStallBypassFrames {
            reportComposerStalled(reason: "\(run) frames sent as the base layer without a free GPU slot")
        }
    }

    private func noteComposeProgress() {
        withBacklog {
            guard composeStallEpisodes > 0 else { return }
            composeHealthyRun += 1
            if composeHealthyRun >= Self.composeHealthyFramesToResetStalls { composeStallEpisodes = 0; composeHealthyRun = 0 }
        }
    }

    private func reportComposerStalled(reason: String) {
        guard withBacklog({ let f = !composeStallEscalated; composeStallEscalated = true; return f }) else { return }
        let error = VideoDecoderError.composerStalled
        let handler = sync { () -> (@Sendable (Error) -> Void)? in
            if primaryOpenFailure == nil { primaryOpenFailure = error }
            return _onFatalDecodeError
        }
        EngineLog.emitLazy("[DualLayerVideoDecoder] compose stalled for good (\(reason)); reporting a fatal decode error", category: .swPlayback)
        handler?(error)
    }

    private func acquireSlotOrStall(_ req: ComposeRequest, _ composer: any FelComposing) -> SlotOutcome {
        if withBacklog({ composeStalled }) {
            guard composer.acquireSlot(timeout: .now()) else { return isRetired(req) ? .retired : .stalled }
            endStallModeOnProgress(); return .acquired
        }
        var timedOut = 0
        while true {
            if composer.acquireSlot(timeout: .now() + composeStallSlice) { return .acquired }
            if isRetired(req) { return .retired }
            timedOut += 1
            if timedOut >= Self.composeStallSlices {
                #if DEBUG
                stallVerdictHookForTesting?()
                #endif
                return enterStallMode(epoch: req.epoch) ? .stalled : .retired
            }
        }
    }

    private func composeOnQueue(_ req: ComposeRequest, composer: any FelComposing) {
        guard !isRetired(req) else { leaveComposeBacklog(); finishComposeRequest(); return }
        let inPlace = FelResidualMeasure.stride == 0 && req.composesIntoBase && !withResult({ inPlaceOffAfterFault })
            && composer.canComposeInPlace(baseBuffer: req.base, params: req.params)
        if !inPlace, !withBacklog({ composeStalled }), let concrete = composer as? DoviFelComposer {
            FelResidualMeasure.sampleIfDue(composer: concrete, base: req.base, enhancement: req.enhancement,
                                           params: req.params, frameIndex: req.frameIndex, pts: req.pts)
        }
        let outcome = acquireSlotOrStall(req, composer)
        leaveComposeBacklog()
        switch outcome {
        case .retired: finishComposeRequest(); return
        case .stalled:
            noteStalledBypass()
            deliverBaseLayer(ticket: req.ticket, epoch: req.epoch, key: req.key, buffer: req.base, pts: req.pts, hdr10Data: req.hdr10Data, metadata: req.metadata)
            finishComposeRequest(); return
        case .acquired: noteComposeProgress()
        }
        guard !isRetired(req) else { composer.releaseSlot(); finishComposeRequest(); return }

        let fallback = SendableBuffer(value: req.base)
        let ticket = req.ticket, epoch = req.epoch, key = req.key, pts = req.pts
        let hdr10Data = req.hdr10Data, metadata = req.metadata, arrived = req.arrived, delivery = orderedDelivery

        if inPlace {
            composer.composeInPlaceAsyncWithAcquiredSlot(
                baseBuffer: req.base, enhancementBuffer: req.enhancement, params: req.params, frameIndex: req.frameIndex
            ) { [weak self] result in
                self?.recordComposeResult(success: result == .composed)
                switch result {
                case .composed:
                    delivery.fulfil(ticket: ticket, epoch: epoch, DeliveredFrame(buffer: fallback, pts: pts, hdr10Data: hdr10Data, dmNAL: metadata.composed))
                case .baseIntact:
                    EngineLog.emitLazy("[DualLayerVideoDecoder] compose failed (\(arrived)): pts=\(String(format: "%.3f", pts.seconds))", category: .swPlayback, level: .verbose)
                    let dm = self?.resolveBaseLayerNAL(key: key, metadata: metadata) ?? metadata.baseLayer ?? metadata.composed
                    delivery.fulfil(ticket: ticket, epoch: epoch, DeliveredFrame(buffer: fallback, pts: pts, hdr10Data: hdr10Data, dmNAL: dm))
                case .baseCorrupted:
                    EngineLog.emitLazy("[DualLayerVideoDecoder] compose failed after writing began (\(arrived)): pts=\(String(format: "%.3f", pts.seconds)); frame dropped", category: .swPlayback)
                    self?.handleInPlaceCorruption()
                    delivery.skip(ticket: ticket, epoch: epoch)
                }
                self?.finishComposeRequest()
            }
            return
        }
        composer.composeAsyncWithAcquiredSlot(
            baseBuffer: req.base, enhancementBuffer: req.enhancement, params: req.params, frameIndex: req.frameIndex
        ) { [weak self] composed in
            self?.recordComposeResult(success: composed != nil)
            let dm: [UInt8]?
            if composed != nil { dm = metadata.composed }
            else {
                EngineLog.emitLazy("[DualLayerVideoDecoder] compose failed (\(arrived)): pts=\(String(format: "%.3f", pts.seconds))", category: .swPlayback, level: .verbose)
                dm = self?.resolveBaseLayerNAL(key: key, metadata: metadata) ?? metadata.baseLayer ?? metadata.composed
            }
            delivery.fulfil(ticket: ticket, epoch: epoch, DeliveredFrame(buffer: SendableBuffer(value: composed ?? fallback.value), pts: pts, hdr10Data: hdr10Data, dmNAL: dm))
            self?.finishComposeRequest()
        }
    }

    private func handleInPlaceCorruption() {
        let first = withResult { () -> Bool in
            composeStats.inPlaceDropped += 1
            let f = !inPlaceOffAfterFault; inPlaceOffAfterFault = true; return f
        }
        if first {
            EngineLog.emitLazy("[DualLayerVideoDecoder] in-place compose failed on the GPU; composing into the output pool from here on, so a failed frame shows its base layer instead of being dropped", category: .swPlayback)
        }
    }

    private func recordComposeResult(success: Bool) {
        withResult { if success { composeStats.composed += 1; totalComposedFrames += 1 } else { composeStats.failures += 1 } }
    }

    // MARK: - Frame Pairing

    private func pairOrMissingRPU(ticket: UInt64, epoch: UInt64, key: Int64, base: CVPixelBuffer, el: CVPixelBuffer,
                                  pts: CMTime, hdr10: Data?, metadata: FrameSideDataRing.DisplayMetadataPayload, arrived: String) -> PairingOutcome {
        noteSettledBaseLayer(key: key)
        guard let params = sideDataRing.removeParams(key: key) else {
            EngineLog.emitLazy("[DualLayerVideoDecoder] bypass, missing RPU: key=\(key)", category: .swPlayback, level: .verbose)
            summary.bypassNoRPU += 1
            return .bypass(BypassRequest(ticket: ticket, epoch: epoch, key: key, buffer: base, pts: pts, hdr10Data: hdr10, metadata: metadata, reason: "missing-rpu"))
        }
        let idx = nextComposeFrameIndex(pts: pts)
        return .compose(ComposeRequest(ticket: ticket, epoch: epoch, key: key, base: base, enhancement: el, params: params,
                                       frameIndex: idx, pts: pts, hdr10Data: hdr10, metadata: metadata, arrived: arrived, composesIntoBase: composesIntoBaseBuffers))
    }

    func handleBaseLayerFrame(baseBuffer: CVPixelBuffer, pts: CMTime, hdr10Data: Data?) {
        let (clockProvider, sampleEpoch) = sync { (renderClock, _feedEpoch) }
        let sampled = clockProvider?()
        let (outcome, due): (PairingOutcome, [BypassRequest]) = sync {
            let clock = _feedEpoch == sampleEpoch ? sampled : nil
            guard !isClosed, !draining else { return (.queued, []) }
            guard isFEL, !isMEL, enhancementDecoder != nil, composer != nil else {
                EngineLog.emitLazy("[DualLayerVideoDecoder] bypass, single layer: isFEL=\(isFEL), isMEL=\(isMEL), enhDecoder=\(enhancementDecoder != nil)", category: .swPlayback, level: .verbose)
                if isFEL && !isMEL && enhancementDecoder == nil { summary.bypassNoELDecoder += 1 }
                let k = Self.canonicalKey(pts: pts)
                return (.bypass(BypassRequest(ticket: nextDeliveryTicket(), epoch: _feedEpoch, key: k, buffer: baseBuffer, pts: pts, hdr10Data: hdr10Data, metadata: sideDataRing.removeDisplayMetadataPayload(key: k), reason: "single-layer")), [])
            }
            let key = Self.canonicalKey(pts: pts), ticket = nextDeliveryTicket(), epoch = _feedEpoch
            let metadata = sideDataRing.removeDisplayMetadataPayload(key: key)
            blArrivalSeq &+= 1; let seq = blArrivalSeq
            if pts.isNumeric {
                for wk in Array(blFrameQueue.keys) { if let w = blFrameQueue[wk] { blFrameQueue[wk]?.deadline = min(w.deadline, pts.seconds) } }
            }
            guard key != Int64.min else {
                EngineLog.emitLazy("[DualLayerVideoDecoder] bypass, no timestamp: base-layer frame has nothing to pair on", category: .swPlayback, level: .verbose)
                return (.bypass(BypassRequest(ticket: ticket, epoch: epoch, key: key, buffer: baseBuffer, pts: pts, hdr10Data: hdr10Data, metadata: metadata, reason: "no-pts")), collectDueBypassesAndRearm(clock: clock))
            }
            let absentInAU = takeEnhancementAbsent(key: key)
            let mKey = elFrameQueue[key] != nil ? key : elFrameQueue.keys.first(where: { FrameSideDataRing.isWithinJitter($0, key) })
            if let mKey, let elBuffer = elFrameQueue.removeValue(forKey: mKey) {
                return (pairOrMissingRPU(ticket: ticket, epoch: epoch, key: key, base: baseBuffer, el: elBuffer, pts: pts, hdr10: hdr10Data, metadata: metadata, arrived: "base layer arrived last"), collectDueBypassesAndRearm(clock: clock))
            } else if absentInAU {
                EngineLog.emitLazy("[DualLayerVideoDecoder] bypass, no enhancement layer in the access unit: key=\(key)", category: .swPlayback, level: .verbose)
                summary.bypassNoELInAU += 1; noteSettledBaseLayer(key: key)
                return (.bypass(BypassRequest(ticket: ticket, epoch: epoch, key: key, buffer: baseBuffer, pts: pts, hdr10Data: hdr10Data, metadata: metadata, reason: "no-el-in-au")), collectDueBypassesAndRearm(clock: clock))
            }
            EngineLog.emitLazy("[DualLayerVideoDecoder] queued base layer: pts=\(String(format: "%.3f", pts.seconds)) key=\(key), elCount=\(elFrameQueue.count)", category: .swPlayback, level: .verbose)
            var displaced: BypassRequest?
            if let old = blFrameQueue[key] {
                displaced = BypassRequest(ticket: old.ticket, epoch: epoch, key: key, buffer: old.buffer, pts: old.pts, hdr10Data: old.side.hdr10Data, metadata: old.side.metadata, reason: "duplicate-key")
                noteSettledBaseLayer(key: key)
            }
            blFrameQueue[key] = WaitingBaseFrame(buffer: baseBuffer, pts: pts, ticket: ticket, seq: seq, side: FrameSideData(hdr10Data: hdr10Data, metadata: metadata),
                                                 deadline: pts.isNumeric ? pts.seconds : .infinity, arrivedAt: renderClock != nil ? uptimeProvider() : 0)
            summary.maxObservedSkew = max(summary.maxObservedSkew, max(blFrameQueue.count, elFrameQueue.count))
            var due = collectDueBypassesAndRearm(clock: clock)
            if let displaced { due.insert(displaced, at: 0) }
            return (.queued, due)
        }
        for req in due { fulfilBypass(req) }
        dispatchOutcome(outcome)
        maybeEmitSummary()
    }

    func handleEnhancementLayerFrame(elBuffer: CVPixelBuffer, pts: CMTime) {
        let outcome: PairingOutcome = sync {
            guard !isClosed, !draining, composer != nil else { return .queued }
            let key = Self.canonicalKey(pts: pts)
            guard key != Int64.min else { return .queued }
            if settledBlKeys.contains(where: { FrameSideDataRing.isWithinJitter($0, key) }) {
                EngineLog.emitLazy("[DualLayerVideoDecoder] dropped stale enhancement layer: key=\(key), already settled", category: .swPlayback, level: .verbose)
                summary.dropStaleEL += 1; return .queued
            }
            let matchingBlKey = blFrameQueue[key] != nil ? key : blFrameQueue.keys.first(where: { FrameSideDataRing.isWithinJitter($0, key) })
            if let mKey = matchingBlKey, let w = blFrameQueue.removeValue(forKey: mKey) {
                return pairOrMissingRPU(ticket: w.ticket, epoch: _feedEpoch, key: mKey, base: w.buffer, el: elBuffer, pts: w.pts, hdr10: w.side.hdr10Data, metadata: w.side.metadata, arrived: "enhancement layer arrived last")
            }
            EngineLog.emitLazy("[DualLayerVideoDecoder] queued enhancement layer: pts=\(String(format: "%.3f", pts.seconds)) key=\(key), blCount=\(blFrameQueue.count)", category: .swPlayback, level: .verbose)
            elFrameQueue[key] = elBuffer
            summary.maxObservedSkew = max(summary.maxObservedSkew, max(blFrameQueue.count, elFrameQueue.count))
            if elFrameQueue.count > Self.maxEnhancementLayerQueueFrames {
                for k in elFrameQueue.keys.sorted().prefix(elFrameQueue.count - Self.maxEnhancementLayerQueueFrames) {
                    EngineLog.emitLazy("[DualLayerVideoDecoder] pruned enhancement layer: key=\(k)", category: .swPlayback, level: .verbose)
                    elFrameQueue.removeValue(forKey: k); summary.prunedEL += 1
                }
            }
            return .queued
        }
        dispatchOutcome(outcome)
        maybeEmitSummary()
    }

    private func dispatchOutcome(_ outcome: PairingOutcome) {
        switch outcome {
        case .queued: break
        case .bypass(let req): fulfilBypass(req)
        case .compose(let req): runCompose(req)
        }
    }

    private func recordSideData(key: Int64, params: DoviMetalParams?, dmNAL: [UInt8]?, baseLayerNAL: [UInt8]? = nil,
                                rawRPU: [UInt8]? = nil, rawRPUIsFEL: Bool = false, usesPrevious: Bool, disableResidual: Bool = false) {
        var rParams = params, rNAL = dmNAL, rBL = baseLayerNAL, rRaw = rawRPU, rIsFEL = rawRPUIsFEL
        if let params {
            lastGood = LastGoodRPU(params: params, dmNAL: dmNAL, baseLayerNAL: baseLayerNAL, rawRPU: rawRPU, rawRPUIsFEL: rawRPUIsFEL, borrowedRun: 0)
        } else if let last = lastGood.params {
            if usesPrevious {
                var borrowed = last
                if disableResidual { borrowed.flags.insert(.disableResidual) } else { borrowed.flags.remove(.disableResidual) }
                rParams = borrowed; rNAL = dmNAL ?? lastGood.dmNAL; rBL = baseLayerNAL ?? lastGood.baseLayerNAL
                if rRaw == nil { rRaw = lastGood.rawRPU; rIsFEL = lastGood.rawRPUIsFEL }
            } else if lastGood.borrowedRun < Self.maxBorrowedParamsRun {
                lastGood.borrowedRun += 1; summary.borrowedParams += 1
                rParams = last; rNAL = dmNAL ?? lastGood.dmNAL; rBL = baseLayerNAL ?? lastGood.baseLayerNAL
                if rRaw == nil { rRaw = lastGood.rawRPU; rIsFEL = lastGood.rawRPUIsFEL }
                EngineLog.emitLazy("[DualLayerVideoDecoder] RPU missing for key=\(key); reusing the previous frame's parameters (\(lastGood.borrowedRun)/\(Self.maxBorrowedParamsRun))", category: .swPlayback, level: .verbose)
            }
        }
        guard rParams != nil || rNAL != nil || rBL != nil || rRaw != nil else { return }
        sideDataRing.insert(key: key, params: rParams, dmNAL: rNAL, baseLayerNAL: rBL, rawRPU: rRaw, rawRPUIsFEL: rIsFEL)
    }

    private func noteSettledBaseLayer(key: Int64) {
        settledBlKeys.append(key)
        if settledBlKeys.count > Self.settledKeyMemory { settledBlKeys.removeFirst(settledBlKeys.count - Self.settledKeyMemory) }
        for k in elFrameQueue.keys where FrameSideDataRing.isWithinJitter(k, key) {
            EngineLog.emitLazy("[DualLayerVideoDecoder] dropped stale enhancement layer: key=\(k), base \(key) settled", category: .swPlayback, level: .verbose)
            elFrameQueue.removeValue(forKey: k); summary.dropStaleEL += 1
        }
    }

    func noteEnhancementAbsent(key: Int64) {
        elAbsentKeys.append(key)
        if elAbsentKeys.count > Self.settledKeyMemory { elAbsentKeys.removeFirst(elAbsentKeys.count - Self.settledKeyMemory) }
    }

    private func takeEnhancementAbsent(key: Int64) -> Bool {
        guard let i = elAbsentKeys.firstIndex(where: { FrameSideDataRing.isWithinJitter($0, key) }) else { return false }
        elAbsentKeys.remove(at: i); return true
    }

    // MARK: - Deadlines, Sweeps & Observability

    private func collectDueBypasses(clock: RenderClockSample?) -> [BypassRequest] {
        let hasClock = renderClock != nil, margin = deadlineMargin, now = hasClock ? uptimeProvider() : 0
        var due: [BypassRequest] = []
        for k in blFrameQueue.keys.sorted() {
            guard let e = blFrameQueue[k] else { continue }
            let newer = blArrivalSeq &- e.seq, waited = now - e.arrivedAt
            let cause: ReleaseCause? = if !hasClock {
                newer >= UInt64(Self.maxLayerSkewFrames) ? .backstop : nil
            } else if newer >= UInt64(Self.maxDeadlineHoldFrames) {
                .backstop
            } else if let clock, clock.running, clock.seconds.isFinite {
                waited >= graceFor(deadline: e.deadline, clockSeconds: clock.seconds) && e.deadline - margin <= clock.seconds ? .deadline : nil
            } else {
                waited >= (clock?.prerolling == true ? margin : Self.heldClockWallBound) ? .heldWall : nil
            }
            guard let cause else { continue }
            blFrameQueue.removeValue(forKey: k)
            switch cause {
            case .deadline: summary.bypassDeadline += 1
            case .heldWall: summary.bypassHeldWall += 1
            case .backstop: summary.bypassBackstop += 1
            }
            EngineLog.emitLazy("[DualLayerVideoDecoder] bypass, no enhancement layer arrived (\(cause.rawValue)): pts=\(String(format: "%.3f", e.pts.seconds)) key=\(k)", category: .swPlayback, level: .verbose)
            noteSettledBaseLayer(key: k)
            due.append(BypassRequest(ticket: e.ticket, epoch: _feedEpoch, key: k, buffer: e.buffer, pts: e.pts,
                                     hdr10Data: e.side.hdr10Data, metadata: e.side.metadata, reason: cause.rawValue))
        }
        assert(blFrameQueue.count <= (hasClock ? Self.maxDeadlineHoldFrames : Self.maxLayerSkewFrames))
        return due
    }

    private func collectDueBypassesAndRearm(clock: RenderClockSample?) -> [BypassRequest] {
        let due = collectDueBypasses(clock: clock); scheduleDeadlineSweepIfNeeded(clock: clock); return due
    }

    private func nextSweepDelay(clock: RenderClockSample?, now: TimeInterval) -> TimeInterval? {
        guard !blFrameQueue.isEmpty else { return nil }
        let margin = deadlineMargin
        var earliest = Double.infinity
        for e in blFrameQueue.values {
            let due: TimeInterval
            if let clock, clock.running, clock.seconds.isFinite {
                let rate = max(clock.rate, 0.5)
                let untilDeadline = (e.deadline - margin - clock.seconds) / rate
                let graceEnd = e.arrivedAt + graceFor(deadline: e.deadline, clockSeconds: clock.seconds) - now
                due = max(min(graceEnd, (e.deadline - clock.seconds) / rate), untilDeadline)
            } else {
                due = e.arrivedAt + (clock?.prerolling == true ? margin : Self.heldClockWallBound) - now
            }
            earliest = min(earliest, due)
        }
        return min(max(earliest, Self.minSweepDelay), Self.maxSweepDelay)
    }

    private func scheduleDeadlineSweepIfNeeded(clock: RenderClockSample?) {
        guard renderClock != nil, !isClosed, !draining else { return }
        let now = uptimeProvider()
        guard let delay = nextSweepDelay(clock: clock, now: now) else { return }
        let fire = now + delay
        if deadlineSweepScheduled, sweepFireUptime <= fire + 0.001 { return }
        sweepGeneration &+= 1; let gen = sweepGeneration
        deadlineSweepScheduled = true; sweepFireUptime = fire
        Self.deadlineSweepQueue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.runDeadlineSweep(generation: gen) }
    }

    func runDeadlineSweep() { runDeadlineSweep(generation: nil) }

    private func runDeadlineSweep(generation: UInt64?) {
        guard let (provider, epoch) = sync({ () -> ((@Sendable () -> RenderClockSample?)?, UInt64)? in
            if let generation, generation != sweepGeneration { return nil }
            sweepGeneration &+= 1; deadlineSweepScheduled = false
            return (renderClock, _feedEpoch)
        }) else { return }
        let clock = provider?()
        let due = sync { !isClosed && !draining && _feedEpoch == epoch ? collectDueBypassesAndRearm(clock: clock) : [] }
        for req in due { fulfilBypass(req) }
    }

    #if DEBUG
    var summaryTimestampProviderForTesting: (() -> TimeInterval)?
    var summarySinkForTesting: ((String, EngineLog.Level) -> Void)?
    var totalsSinkForTesting: ((String) -> Void)?
    #endif

    func maybeEmitSummary() {
        #if DEBUG
        let now = summaryTimestampProviderForTesting?() ?? ProcessInfo.processInfo.systemUptime
        #else
        let now = ProcessInfo.processInfo.systemUptime
        #endif
        guard let snap = sync({ () -> (ComposeCounters, SummaryCounters, String?, (any FelComposing)?, Double?)? in
            guard isFEL, !isMEL else { return nil }
            if lastSummaryTimestamp == 0 { lastSummaryTimestamp = now; return nil }
            guard now - lastSummaryTimestamp >= Self.summaryIntervalSeconds else { return nil }
            let c = withResult { let prev = composeStats; composeStats = ComposeCounters(); return prev }
            let s = summary; summary = SummaryCounters()
            summary.maxObservedSkew = max(blFrameQueue.count, elFrameQueue.count)
            lastSummaryTimestamp = now
            totals.composed += c.composed; totals.bypassDeadline += s.bypassDeadline
            totals.bypassHeldWall += s.bypassHeldWall; totals.bypassBackstop += s.bypassBackstop
            var tLine: String?
            if totals.sum != totals.lastLoggedSum, totals.lastLogTimestamp.map({ now - $0 >= Self.totalsLogIntervalSeconds }) ?? true {
                totals.lastLogTimestamp = now; totals.lastLoggedSum = totals.sum
                tLine = Self.totalsLine(composed: totals.composed, bypassDeadline: totals.bypassDeadline,
                                        bypassHeldWall: totals.bypassHeldWall, bypassBackstop: totals.bypassBackstop)
            }
            return (c, s, tLine, composer, streamFrameRate)
        }) else { return }

        let (c, s, totalsLine, activeComposer, frameRate) = snap
        let gpuMs = activeComposer?.meanGPUTimeMs
        let line = "[DualLayerVideoDecoder] summary: composed=\(c.composed), composeFailures=\(c.failures), bypassNoELInAU=\(s.bypassNoELInAU), bypassDeadline=\(s.bypassDeadline), bypassHeldWall=\(s.bypassHeldWall), bypassBackstop=\(s.bypassBackstop), bypassNoELDecoder=\(s.bypassNoELDecoder), bypassEndOfStream=\(s.bypassEndOfStream), bypassNoRPU=\(s.bypassNoRPU), mappingFallback=\(c.mappingFallback), staleELDropped=\(s.dropStaleEL), prunedEL=\(s.prunedEL), borrowedParams=\(s.borrowedParams), maxSkew=\(s.maxObservedSkew), peakGpuSlots=\(activeComposer?.takePeakSlotsInUse() ?? 0), poolBuffers=\(activeComposer?.allocatedPoolBuffers ?? 0), inPlaceTotal=\(activeComposer?.inPlaceComposedFrames ?? 0), inPlaceDropped=\(c.inPlaceDropped), bypassComposeStalled=\(c.bypassStalled), bypassQueueWaitMaxMs=\(String(format: "%.1f", c.bypassQueueWaitMaxMs)), deliveryPendingPeak=\(orderedDelivery.takePeakPendingCount()), meanGpuMs=\(gpuMs.map { String(format: "%.1f", $0) } ?? "n/a")"
        let level: EngineLog.Level = c.failures > 0 || c.inPlaceDropped > 0 || c.bypassStalled > 0 ? .info : .verbose
        EngineLog.emitLazy(line, category: .swPlayback, level: level)
        #if DEBUG
        summarySinkForTesting?(line, level)
        #endif
        if let totalsLine {
            EngineLog.emitLazy(totalsLine, category: .swPlayback, level: .info)
            #if DEBUG
            totalsSinkForTesting?(totalsLine)
            #endif
        }
        if let gpuMs, Self.composeCannotKeepUp(meanGpuMs: gpuMs, frameRate: frameRate),
           sync({ let f = !composeCannotKeepUpWarned; composeCannotKeepUpWarned = true; return f }) {
            EngineLog.emitLazy("[DualLayerVideoDecoder] compositions cannot keep up with the stream's frame rate: mean GPU time \(String(format: "%.1f", gpuMs)) ms exceeds the frame interval \(String(format: "%.1f", 1000 / (frameRate ?? 1))) ms", category: .swPlayback)
        }
        activeComposer?.flushTextureCache()
    }

    static func totalsLine(composed: Int, bypassDeadline: Int, bypassHeldWall: Int, bypassBackstop: Int) -> String {
        "[DualLayerVideoDecoder] totals: composed=\(composed), bypassDeadline=\(bypassDeadline), bypassHeldWall=\(bypassHeldWall), bypassBackstop=\(bypassBackstop)"
    }

    static func composeCannotKeepUp(meanGpuMs: Double, frameRate: Double?) -> Bool {
        guard let frameRate, frameRate > 0 else { return false }
        return meanGpuMs > 1000 / frameRate
    }

    // MARK: - Flush, Drain, Rebuild & Close

    func flush() {
        #if DEBUG
        flushWillTakeLifecycleLockHookForTesting?()
        #endif
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard let (clearedStall, primary, el) = sync({ () -> (Bool, any SingleLayerVideoDecoder, (any SingleLayerVideoDecoder)?)? in
            guard !isClosed else { return nil }
            _feedEpoch &+= 1
            let cleared = resetComposeBacklog(epoch: _feedEpoch)
            draining = true; pictureAlignment.reset(); lastGood = LastGoodRPU()
            sideDataRing.removeAll(); elAbsentKeys.removeAll()
            primaryDecoder.adoptFeedEpoch(_feedEpoch); enhancementDecoder?.adoptFeedEpoch(_feedEpoch)
            orderedDelivery.resetAsync(epoch: _feedEpoch, nextTicket: deliveryNextTicket)
            return (cleared, primaryDecoder, enhancementDecoder)
        }) else { return }
        if clearedStall { EngineLog.emitLazy("[DualLayerVideoDecoder] compose stall cleared by flush", category: .swPlayback) }
        #if DEBUG
        flushRaceHookForTesting?()
        #endif
        orderedDelivery.barrier()
        primary.flushKeepingEpoch()
        el?.flushKeepingEpoch()
        sync {
            draining = false; blFrameQueue.removeAll(); elFrameQueue.removeAll()
            deadlineSweepScheduled = false; sweepGeneration &+= 1; blArrivalSeq = 0; settledBlKeys.removeAll()
            let composed = withResult { let v = composeStats.composed; composeStats = ComposeCounters(); return v }
            totals.composed += composed; totals.bypassDeadline += summary.bypassDeadline
            totals.bypassHeldWall += summary.bypassHeldWall; totals.bypassBackstop += summary.bypassBackstop
            summary = SummaryCounters(); lastSummaryTimestamp = 0
        }
        composer?.flush()
    }

    func drainForEndOfStream() {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard let (primary, el) = sync({ () -> (any SingleLayerVideoDecoder, (any SingleLayerVideoDecoder)?)? in
            isClosed ? nil : (primaryDecoder, enhancementDecoder)
        }) else { return }
        primary.flushKeepingEpoch(); el?.flushKeepingEpoch()
        let unpaired: [BypassRequest] = sync {
            blFrameQueue.keys.sorted().compactMap { k in
                guard let e = blFrameQueue.removeValue(forKey: k) else { return nil }
                summary.bypassEndOfStream += 1; noteSettledBaseLayer(key: k)
                return BypassRequest(ticket: e.ticket, epoch: _feedEpoch, key: k, buffer: e.buffer,
                                     pts: e.pts, hdr10Data: e.side.hdr10Data, metadata: e.side.metadata, reason: "end-of-stream")
            }
        }
        for req in unpaired { fulfilBypass(req) }
        let deadline = Date(timeIntervalSinceNow: Self.endOfStreamComposeWait)
        withResult {
            while composeRequestsStarted != composeRequestsHandedOff {
                if !composeResultCondition.wait(until: deadline) { break }
            }
        }
        orderedDelivery.barrier()
    }

    @discardableResult
    func rebuildSession() -> Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard let (primary, enhancement, primaryOpen, epoch) = sync({ () -> (any SingleLayerVideoDecoder, (any SingleLayerVideoDecoder)?, Bool, UInt64)? in
            isClosed ? nil : (primaryDecoder, enhancementDecoder, primaryDecoderInitialized, _feedEpoch)
        }) else { return false }
        let okPrimary = !primaryOpen || ((primary as? HardwareVideoDecoder)?.rebuildSession() ?? true)
        let okEL = (enhancement as? HardwareVideoDecoder)?.rebuildSession() ?? true
        primary.adoptFeedEpoch(epoch); enhancement?.adoptFeedEpoch(epoch)
        sync { sessionLossReported = false }
        return okPrimary && okEL
    }

    func close() {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        let (clearedStall, el) = sync { () -> (Bool, (any SingleLayerVideoDecoder)?) in
            _feedEpoch &+= 1
            let cleared = resetComposeBacklog(epoch: _feedEpoch)
            draining = false; deliveryNextTicket = 0; pictureAlignment = Self.makeAlignment()
            blFrameQueue.removeAll(); elFrameQueue.removeAll(); elAbsentKeys.removeAll()
            deadlineSweepScheduled = false; sweepGeneration &+= 1; blArrivalSeq = 0; settledBlKeys.removeAll()
            lastGood = LastGoodRPU(); sideDataRing.removeAll()
            withResult { composeStats = ComposeCounters(); loggedMappingFallback = false }
            summary = SummaryCounters(); lastSummaryTimestamp = 0; totals = SessionTotals()
            isFEL = false; isMEL = false; streamClassified = false; frameIndex = 0
            primaryDecoderInitialized = false; blPS = ParameterSetCache(); elPS = ParameterSetCache()
            enhancementOpenFailure = nil; timeBase = AVRational(num: 1, den: 90000)
            streamFrameRate = nil; _skipUntilPTS = nil; isClosed = true
            let prevEL = enhancementDecoder; enhancementDecoder = nil
            orderedDelivery.resetAsync(epoch: _feedEpoch, nextTicket: deliveryNextTicket)
            return (cleared, prevEL)
        }
        if clearedStall { EngineLog.emitLazy("[DualLayerVideoDecoder] compose stall cleared by close", category: .swPlayback) }
        orderedDelivery.barrier(); orderedDelivery.setOnFrame(nil)
        primaryDecoder.close(); el?.close()
        composer?.flush(); composer?.releaseOutputPool()
    }

    // MARK: - Test Seams

    #if DEBUG
    var flushRaceHookForTesting: (() -> Void)?, stallVerdictHookForTesting: (() -> Void)?, flushWillTakeLifecycleLockHookForTesting: (() -> Void)?
    var feedEpochForTesting: UInt64 { sync { _feedEpoch } }
    var isComposeStalledForTesting: Bool { withBacklog { composeStalled } }
    var isInPlaceOffAfterFaultForTesting: Bool { withResult { inPlaceOffAfterFault } }
    var primaryOutputIsModifiableForTesting: Bool { (primaryDecoder as? HardwareVideoDecoder)?.outputIsModifiable([]) ?? false }
    var outstandingComposeRequestsForTesting: Int { withResult { composeRequestsStarted - composeRequestsHandedOff } }
    func quiesceForTesting() {
        withResult { while composeRequestsStarted != composeRequestsHandedOff { composeResultCondition.wait() } }
        orderedDelivery.barrier()
    }
    func setFrameIndexForTesting(_ value: UInt32) { sync { frameIndex = value } }
    func invalidateSessionsForTesting() {
        let (p, e) = sync { (primaryDecoder, enhancementDecoder) }
        (p as? HardwareVideoDecoder)?.invalidateSessionForTesting(); (e as? HardwareVideoDecoder)?.invalidateSessionForTesting()
    }
    func raceTicketForTesting(buffer: CVPixelBuffer, pts: CMTime) {
        let (ticket, epoch) = sync { (nextDeliveryTicket(), _feedEpoch) }
        orderedDelivery.fulfil(ticket: ticket, epoch: epoch, DeliveredFrame(buffer: SendableBuffer(value: buffer), pts: pts, hdr10Data: nil, dmNAL: nil))
    }
    #endif

    func primeForTesting(enhancementLayer: Bool) { primeStreamForTesting(enhancementLayer ? .fel : .undetermined) }
    func primeStreamForTesting(_ kind: DoviRpuConverter.StreamKind) {
        sync {
            streamClassified = true
            switch kind {
            case .fel:
                isFEL = true; isMEL = false
                if enhancementDecoder == nil, composer != nil { let d = HardwareVideoDecoder(); d.useCustomBlockSource = true; enhancementDecoder = d }
            case .mel: isFEL = false; isMEL = true; enhancementDecoder = nil
            case .undetermined: isFEL = false; isMEL = false; enhancementDecoder = nil
            }
        }
    }
    func classifyPacketResultForTesting(_ result: DoviRpuConverter.DualLayerPacketResult) { applyStreamClassification(DoviRpuConverter.classifyStream(result)) }
    var enhancementFeedEpochForTesting: UInt64? { (sync { enhancementDecoder } as? HardwareVideoDecoder)?.feedEpoch }
    var streamClassification: DoviRpuConverter.StreamKind { sync { isMEL ? .mel : (isFEL ? .fel : .undetermined) } }
    var streamClassificationForTesting: DoviRpuConverter.StreamKind { streamClassification }
    func engagesEnhancementLayerForTesting() -> Bool { sync { isFEL && !isMEL && composer != nil } }

    struct DecoderStateSnapshot: Sendable {
        var isClosed: Bool, isFEL: Bool, isMEL: Bool, streamClassified: Bool, primaryDecoderInitialized: Bool
        var frameIndex: UInt32, enhancementEngaged: Bool
        var blQueueCount: Int, elQueueCount: Int, rpuCacheCount: Int, dmRpuCacheCount: Int
        var deliveryPendingCount: Int, deliveryNextTicket: UInt64, deliveryNextToEmit: UInt64
        var deliveryStallSkippedTickets: UInt64, feedEpoch: UInt64, draining: Bool
        var timeBaseNum: Int32, timeBaseDen: Int32
        var hasBLVPS: Bool, hasBLSPS: Bool, hasBLPPS: Bool, hasELVPS: Bool, hasELSPS: Bool, hasELPPS: Bool
        var hasSkipUntilPTS: Bool, hasOnFrame: Bool, hasComposer: Bool
    }

    var stateSnapshotForTesting: DecoderStateSnapshot {
        var s = sync {
            DecoderStateSnapshot(
                isClosed: isClosed, isFEL: isFEL, isMEL: isMEL, streamClassified: streamClassified, primaryDecoderInitialized: primaryDecoderInitialized,
                frameIndex: frameIndex, enhancementEngaged: isFEL && !isMEL && enhancementDecoder != nil && composer != nil,
                blQueueCount: blFrameQueue.count, elQueueCount: elFrameQueue.count, rpuCacheCount: sideDataRing.paramsCount, dmRpuCacheCount: sideDataRing.dmNALCount,
                deliveryPendingCount: 0, deliveryNextTicket: deliveryNextTicket, deliveryNextToEmit: 0, deliveryStallSkippedTickets: 0,
                feedEpoch: _feedEpoch, draining: draining, timeBaseNum: timeBase.num, timeBaseDen: timeBase.den,
                hasBLVPS: blPS.vps != nil, hasBLSPS: blPS.sps != nil, hasBLPPS: blPS.pps != nil,
                hasELVPS: elPS.vps != nil, hasELSPS: elPS.sps != nil, hasELPPS: elPS.pps != nil,
                hasSkipUntilPTS: _skipUntilPTS != nil, hasOnFrame: false, hasComposer: composer != nil)
        }
        s.deliveryPendingCount = orderedDelivery.pendingCountForTesting; s.deliveryNextToEmit = orderedDelivery.nextToEmitForTesting
        s.deliveryStallSkippedTickets = orderedDelivery.stallSkippedTicketsForTesting; s.hasOnFrame = orderedDelivery.hasOnFrameForTesting
        return s
    }

    func noteEnhancementAbsentForTesting(pts: CMTime) { sync { noteEnhancementAbsent(key: Self.canonicalKey(pts: pts)) } }
    func markPrimaryDecoderOpenForTesting() { sync { primaryDecoderInitialized = true } }
    var deadlineSweepArmedForTesting: Bool { sync { deadlineSweepScheduled } }
    var armedSweepFireUptimeForTesting: TimeInterval? { sync { deadlineSweepScheduled ? sweepFireUptime : nil } }
    var absentEnhancementKeyCountForTesting: Int { sync { elAbsentKeys.count } }
    func seedRPUForTesting(pts: CMTime, params: DoviMetalParams?, displayMetadataNAL: [UInt8]?, baseLayerNAL: [UInt8]? = nil, usesPrevious: Bool = false, disableResidual: Bool = false) {
        sync { recordSideData(key: Self.canonicalKey(pts: pts), params: params, dmNAL: displayMetadataNAL, baseLayerNAL: baseLayerNAL, usesPrevious: usesPrevious, disableResidual: disableResidual) }
    }
}
#endif
