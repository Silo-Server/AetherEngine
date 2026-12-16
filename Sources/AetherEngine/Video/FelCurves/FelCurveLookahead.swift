// Only with the DolbyVisionFelCurves trait (off by default).
#if DolbyVisionFelCurves
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CoreMedia
import CoreVideo
import Dovi
import Foundation

/// Folds a Profile 7 FEL source's enhancement-layer luma residual into each scene's Profile 8.1 RPU curve,
/// buffering one GOP at a time and reopening VideoToolbox sessions only during fits (AE#1209).
final class FelCurveLookahead {
    static let maxBufferedPackets = 1_200
    /// Drift (`FelCurveFit.drift`) past which a carried scene curve is refit at a keyframe, in 12-bit VDR codes.
    static let refitDrift = 8.0
    static let maxReopenFailures = 3

    private let videoStreamIndex: Int32, stream: UnsafeMutablePointer<AVStream>, framing: VideoNALFraming, timeBase: AVRational
    private var buffered: [UnsafeMutablePointer<AVPacket>] = [], bufferedHasVideo = false
    private var ready: [UnsafeMutablePointer<AVPacket>] = [], readyIndex = 0
    private var carried: SceneFold?, carriedValid = false, streamMarksScenes = false

    private var baseDecoder: HardwareVideoDecoder?, enhancementDecoder: HardwareVideoDecoder?, baseDecoderFailed = false
    private var enhancementParameterSets: [[UInt8]]?, storedBaseParameterSets: [[UInt8]]?
    private var baseOpensFromParameterSets = false, baseOpenedFromRecord = false
    private var baseDecoderOpened = false, enhancementDecoderOpened = false, reopenFailures = 0
    private let pictures = PictureStore()

    private(set) var isFolding: Bool?
    private(set) var scenesFitted = 0, scenesWithoutResidual = 0, scenesFailed = 0
    private(set) var keyframeRefits = 0, scenesRecovered = 0, conversionFailures = 0
    private(set) var bypassing = false

    private let foldIsUnseen: () -> Bool, onState: ((DolbyVisionFoldState) -> Void)?
    private var reportedState: DolbyVisionFoldState?

    var state: DolbyVisionFoldState? {
        guard let isFolding else { return nil }
        if !isFolding { return .notApplicable }
        return bypassing ? .paused(.displayWithoutDolbyVision) : (baseDecoderFailed ? .failed : .active)
    }

    init(videoStreamIndex: Int32, stream: UnsafeMutablePointer<AVStream>, framing: VideoNALFraming,
         foldIsUnseen: @escaping () -> Bool = { false }, onState: ((DolbyVisionFoldState) -> Void)? = nil) {
        self.foldIsUnseen = foldIsUnseen; self.onState = onState
        self.videoStreamIndex = videoStreamIndex; self.stream = stream
        self.framing = framing; self.timeBase = stream.pointee.time_base
    }

    deinit { reset(); closeDecoders() }

    func next(read: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            if readyIndex < ready.count {
                let packet = ready[readyIndex]; readyIndex += 1
                if readyIndex == ready.count { ready.removeAll(keepingCapacity: true); readyIndex = 0 }
                return packet
            }
            guard let packet = try read() else {
                guard !buffered.isEmpty else { return nil }
                release(); continue
            }
            let isVideo = packet.pointee.stream_index == videoStreamIndex
            if isVideo, isFolding == nil {
                isFolding = DoviRpuConverter.enhancementLayerType(UnsafePointer(packet), framing: framing) == "FEL"
                if isFolding == true {
                    EngineLog.emitLazy("[FelCurves] FEL source: mapping kept in the Profile 8.1 RPU, enhancement-layer "
                                   + "luma residual folded into its luma curve per scene", category: .session)
                    updateBypass()
                    if !bypassing { _ = openBaseDecoder(keyframe: packet) }
                }
                reportState()
            }
            if isFolding == false || (!isVideo && buffered.isEmpty) { return packet }
            if isVideo, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                if bufferedHasVideo { release() }
                updateBypass()
            }
            if bypassing {
                convert(packet, luma: nil)
                if readyIndex < ready.count { ready.append(packet); continue }
                return packet
            }
            buffered.append(packet)
            if isVideo { bufferedHasVideo = true }
            if buffered.count >= Self.maxBufferedPackets { release() }
        }
    }

    private func updateBypass() {
        let unseen = foldIsUnseen()
        guard unseen != bypassing else { return }
        bypassing = unseen; carried = nil; carriedValid = false
        EngineLog.emitLazy(unseen
            ? "[FelCurves] fold paused: the panel presents HDR without Dolby Vision, so the RPU does not reach "
              + "the picture; packets pass through with the stream's mapping, no GOP held back"
            : "[FelCurves] fold resumed at a keyframe", category: .session)
        reportState()
    }

    private func reportState() {
        guard let state, state != reportedState else { return }
        reportedState = state; onState?(state)
    }

    private func convert(_ packet: UnsafeMutablePointer<AVPacket>, luma: FelCurve?) {
        guard packet.pointee.stream_index == videoStreamIndex else { return }
        if !DoviRpuConverter.convertPacketToProfile81KeepingMapping(
            packet, framing: framing, rewrite: luma.map { curve in { curve.apply(to: $0, component: 0) } }) {
            conversionFailures += 1
            if conversionFailures == 1 {
                EngineLog.emitLazy("[FelCurves] DV P7->8.1 conversion failed for a packet; dropped the RPU, "
                               + "degrading affected frames to the HDR10 base", category: .session)
            }
        }
    }

    func reset() {
        for i in readyIndex..<ready.count { DoviStreamWalker.freePacket(ready[i]) }
        ready.removeAll(); readyIndex = 0
        for packet in buffered { DoviStreamWalker.freePacket(packet) }
        buffered.removeAll(); bufferedHasVideo = false; carried = nil; carriedValid = false
    }

    // MARK: - One GOP

    private struct SceneFold {
        let residual: FelCurve, fallbackLuma: FelCurve
        func luma(for own: FelCurve?) -> FelCurve { own.flatMap { $0.adding(residual) } ?? fallbackLuma }
    }
    private struct Frame { let packet: UnsafeMutablePointer<AVPacket>, pts: Int64, info: FelRpuInfo? }

    private func release() {
        let frames = buffered.compactMap { packet -> Frame? in
            guard packet.pointee.stream_index == videoStreamIndex else { return nil }
            return Frame(packet: packet, pts: DoviStreamWalker.packetPTS(packet), info: Self.rpuInfo(packet, framing: framing))
        }
        for (frame, fold) in zip(frames, folds(for: frames)) { convert(frame.packet, luma: fold?.luma(for: frame.info?.luma)) }
        ready.append(contentsOf: buffered); buffered.removeAll(keepingCapacity: true); bufferedHasVideo = false
    }

    private func folds(for frames: [Frame]) -> [SceneFold?] {
        guard !frames.isEmpty else { return [] }
        let display = frames.indices.sorted { frames[$0].pts < frames[$1].pts }
        guard let spacing = Self.frameSpacing(forSortedTimestamps: display.map { frames[$0].pts }) else {
            carried = nil; carriedValid = false; return Array(repeating: nil, count: frames.count)
        }
        var starts = display.filter { frames[$0].info?.sceneRefresh == true }
        if !starts.isEmpty { streamMarksScenes = true }
        if !carriedValid, let first = display.first, starts.first != first { starts.insert(first, at: 0) }
        if !streamMarksScenes, !starts.contains(0) { starts.append(0) }

        var fitted: [Int: SceneFold?] = [:]
        let keyframe = frames[0]
        let check: Int? = carriedValid && !starts.contains(0) && keyframe.packet.pointee.flags & AV_PKT_FLAG_KEY != 0
            && !starts.contains { frames[$0].pts < keyframe.pts }
            && keyframe.info?.carriesResidual == true && keyframe.info?.luma != nil ? 0 : nil
        let needPictures = starts.filter { frames[$0].info?.carriesResidual == true && frames[$0].info?.luma != nil }
            + (check.map { [$0] } ?? [])
        let decoded = needPictures.isEmpty ? [:] : decode(frames, wanted: Set(needPictures.map { frames[$0].pts }), spacing: spacing)

        for index in starts {
            guard let info = frames[index].info else { fitted[index] = .some(nil); scenesFailed += 1; continue }
            guard info.nlq?.first != nil, info.luma != nil else { fitted[index] = .some(nil); scenesWithoutResidual += 1; continue }
            if let fit = fitScene(info, picture: decoded[frames[index].pts]) { fitted[index] = fit.fold; scenesFitted += 1 }
            else { fitted[index] = .some(nil); scenesFailed += 1 }
        }
        var startSet = Set(starts)
        if let check, let refit = recheck(carried, at: frames[check], picture: decoded[frames[check].pts]) {
            fitted[check] = .some(refit); startSet.insert(check)
        }
        var result = [SceneFold?](repeating: nil, count: frames.count), current = carried
        for index in display {
            if startSet.contains(index), let curves = fitted[index] { current = curves }
            result[index] = current
        }
        carried = current; carriedValid = true
        return result
    }

    private func fitScene(_ info: FelRpuInfo, picture: PicturePair?)
        -> (fold: SceneFold?, residual: FelCurve, samples: FelCurveSamples)? {
        guard let nlq = info.nlq?.first, let luma = info.luma, let picture,
              let samples = FelCurveSampler.samples(base: picture.base, enhancement: picture.enhancement,
                                                    nlq: nlq, elBits: info.elBits) else { return nil }
        let residual = FelCurveFit.lumaResidual(samples, pivots: luma.pivots, vdrBits: info.vdrBits)
        return (luma.adding(residual).map { SceneFold(residual: residual, fallbackLuma: $0) }, residual, samples)
    }

    private func recheck(_ carried: SceneFold?, at frame: Frame, picture: PicturePair?) -> SceneFold? {
        guard let info = frame.info, let fit = fitScene(info, picture: picture), let fold = fit.fold else { return nil }
        if let carried {
            if carried.residual.pivots == fit.residual.pivots,
               FelCurveFit.drift(of: carried.residual, against: fit.residual, on: fit.samples, vdrBits: info.vdrBits) <= Self.refitDrift {
                return nil
            }
            keyframeRefits += 1
        } else { scenesRecovered += 1 }
        return fold
    }

    // MARK: - Decoding

    private struct PicturePair { let base: CVPixelBuffer, enhancement: CVPixelBuffer }

    static func frameSpacing(forSortedTimestamps timestamps: [Int64]) -> Int64? {
        guard timestamps.first != Int64.min else { return nil }
        var minimum: Int64?
        for (earlier, later) in zip(timestamps, timestamps.dropFirst()) where later > earlier {
            let (gap, overflow) = later.subtractingReportingOverflow(earlier)
            guard !overflow else { return nil }
            minimum = min(minimum ?? gap, gap)
        }
        return minimum ?? 1
    }

    private func decode(_ frames: [Frame], wanted: Set<Int64>, spacing: Int64) -> [Int64: PicturePair] {
        guard let base = openBaseDecoder(keyframe: frames.first?.packet) else { return [:] }
        defer { closeDecoders() }
        var enhancementOpenFailed = false
        pictures.begin(wanted: wanted, timeBase: timeBase, frameSpacing: spacing)
        defer { pictures.end() }
        let lastNeeded = frames.lastIndex { wanted.contains($0.pts) } ?? (frames.count - 1)
        for frame in frames[...lastNeeded] {
            guard let copy = av_packet_clone(frame.packet) else { break }
            defer { DoviStreamWalker.freePacket(copy) }
            let layers = DoviRpuConverter.separateDualLayers(copy, framing: framing, extractEL: true, extractParams: false)
            defer { DoviStreamWalker.freePacket(layers.elPacket) }
            base.decode(packet: copy)
            if let el = layers.elPacket {
                if enhancementDecoder == nil, !enhancementOpenFailed {
                    let isKey = frame.packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                    if let sets = Self.parameterSets(in: el) ?? (isKey ? enhancementParameterSets : nil),
                       openEnhancementDecoder(parameterSets: sets) == nil { enhancementOpenFailed = true }
                }
                enhancementDecoder?.decode(packet: el)
            }
        }
        base.flushKeepingEpoch(); enhancementDecoder?.flushKeepingEpoch()
        return pictures.pairs()
    }

    private func openBaseDecoder(keyframe: UnsafeMutablePointer<AVPacket>?) -> HardwareVideoDecoder? {
        if let baseDecoder { return baseDecoder }
        guard !baseDecoderFailed else { return nil }
        let decoder: HardwareVideoDecoder
        do { decoder = try makeBaseDecoder(keyframe: keyframe) }
        catch BaseOpenFailure.awaitingKeyframe { return nil }
        catch {
            reopenFailures += 1
            if baseDecoderOpened, reopenFailures < Self.maxReopenFailures {
                if reopenFailures == 1 {
                    EngineLog.emitLazy("[FelCurves] base-layer decoder failed to reopen: \(error); this fit keeps the stream's mapping", category: .session)
                }
                return nil
            }
            baseDecoderFailed = true
            EngineLog.emitLazy("[FelCurves] base-layer decoder failed to open: \(error); scenes keep the mode 2 mapping", category: .session)
            reportState(); return nil
        }
        baseDecoder = decoder; baseDecoderOpened = true; reopenFailures = 0
        return decoder
    }

    private func makeBaseDecoder(keyframe: UnsafeMutablePointer<AVPacket>?) throws -> HardwareVideoDecoder {
        let store = pictures
        let onFrame: DecodedFrameHandler = { buffer, time, _ in store.put(buffer, at: time, layer: 0) }
        var streamError: Error?
        if !baseOpensFromParameterSets {
            let decoder = HardwareVideoDecoder(); decoder.appliesOutputMetadata = false; decoder.logsOpen = !baseDecoderOpened
            do { try decoder.open(stream: stream, onFrame: onFrame); baseOpenedFromRecord = true; return decoder }
            catch { streamError = error }
        }
        if let keyframe, let sets = Self.inBandBaseParameterSets(in: keyframe, framing: framing) { storedBaseParameterSets = sets }
        guard let sets = storedBaseParameterSets else {
            if !baseDecoderOpened, keyframe.map({ $0.pointee.flags & AV_PKT_FLAG_KEY == 0 }) ?? true { throw BaseOpenFailure.awaitingKeyframe }
            throw streamError ?? VideoDecoderError.noExtradata
        }
        let decoder: HardwareVideoDecoder
        do {
            decoder = try DoviStreamWalker.openDecoder(parameterSets: sets, timeBase: timeBase,
                                                       appliesMetadata: false, logsOpen: !baseDecoderOpened, onFrame: onFrame)
        } catch {
            guard let streamError else { throw error }
            throw BaseOpenFailure.bothRoutes(record: streamError, inBand: error)
        }
        if let streamError, !baseOpenedFromRecord {
            baseOpensFromParameterSets = true
            EngineLog.emitLazy("[FelCurves] base-layer decoder opened from the keyframe's in-band parameter sets; "
                           + "the stream's configuration record did not open one (\(streamError))", category: .session)
        }
        return decoder
    }

    enum BaseOpenFailure: Error, CustomStringConvertible {
        case awaitingKeyframe, bothRoutes(record: Error, inBand: Error)
        var description: String {
            switch self {
            case .awaitingKeyframe: return "no in-band parameter sets before the first keyframe"
            case .bothRoutes(let record, let inBand): return "configuration record: \(record), in-band parameter sets: \(inBand)"
            }
        }
    }

    static func inBandBaseParameterSets(in packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> [[UInt8]]? {
        guard framing == .lengthPrefixed(size: 4) else { return nil }
        return DoviStreamWalker.hevcParameterSets(in: packet, framing: framing, keepAllDistinct: true)
    }

    var holdsDecoders: Bool { baseDecoder != nil || enhancementDecoder != nil }
    private func closeDecoders() { baseDecoder?.close(); baseDecoder = nil; enhancementDecoder?.close(); enhancementDecoder = nil }

    private func openEnhancementDecoder(parameterSets sets: [[UInt8]]) -> HardwareVideoDecoder? {
        enhancementParameterSets = sets
        let store = pictures
        guard let decoder = try? DoviStreamWalker.openDecoder(
            parameterSets: sets, timeBase: timeBase, appliesMetadata: false,
            logsOpen: !enhancementDecoderOpened, onFrame: { buffer, time, _ in store.put(buffer, at: time, layer: 1) }
        ) else { return nil }
        enhancementDecoder = decoder; enhancementDecoderOpened = true; return decoder
    }

    static func enhancementDecoder(from el: UnsafeMutablePointer<AVPacket>, timeBase: AVRational,
                                   onFrame: @escaping DecodedFrameHandler) -> HardwareVideoDecoder? {
        try? DoviStreamWalker.openEnhancementDecoder(from: el, timeBase: timeBase, appliesMetadata: false, logsOpen: true, onFrame: onFrame)
    }

    static func parameterSets(in el: UnsafeMutablePointer<AVPacket>) -> [[UInt8]]? { DoviStreamWalker.hevcParameterSets(in: el) }

    private final class PictureStore: @unchecked Sendable {
        private let lock = NSLock()
        private var wanted: [Int64] = [], tolerance = 0.0, seconds = 0.0, layers: [[Int64: CVPixelBuffer]] = [[:], [:]]

        func begin(wanted: Set<Int64>, timeBase: AVRational, frameSpacing: Int64) {
            lock.withLock {
                self.wanted = Array(wanted); seconds = av_q2d(timeBase)
                tolerance = 0.45 * Double(frameSpacing) * seconds; layers = [[:], [:]]
            }
        }
        func put(_ buffer: CVPixelBuffer, at time: CMTime, layer: Int) {
            let t = CMTimeGetSeconds(time)
            lock.withLock {
                guard t.isFinite, let pts = wanted.first(where: { abs(Double($0) * seconds - t) < tolerance }) else { return }
                layers[layer][pts] = buffer
            }
        }
        func pairs() -> [Int64: PicturePair] {
            lock.withLock {
                var out: [Int64: PicturePair] = [:]
                for (pts, base) in layers[0] { if let el = layers[1][pts] { out[pts] = PicturePair(base: base, enhancement: el) } }
                return out
            }
        }
        func end() { lock.withLock { layers = [[:], [:]]; wanted = [] } }
    }

    private static func rpuInfo(_ packet: UnsafeMutablePointer<AVPacket>, framing: VideoNALFraming) -> FelRpuInfo? {
        guard let data = packet.pointee.data, packet.pointee.size > 4 else { return nil }
        var info: FelRpuInfo?
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, len in
            guard info == nil, (nal[0] >> 1) & 0x3F == 62, let rpu = DoviRpuGuard.parse(nal, len) else { return }
            defer { dovi_rpu_free(rpu) }
            info = FelRpuInfo.read(rpu)
        }
        return info
    }
}
#endif
