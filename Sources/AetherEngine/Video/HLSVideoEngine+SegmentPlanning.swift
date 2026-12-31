import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Epoch opening axis: `presented` (against advertised start, AE#418) and `carried` (source-to-item
/// byte normalization, PR #533). Re-cuts (`isRecut`) sit at their own tfdt and add zero offset (AE#412).
struct EpochAxis: Equatable, Sendable {
    let presented: Double
    let carried: Double
    let isRecut: Bool

    var gateBackoffSeconds: Double { presented - carried }
    var placedOffset: Double { isRecut ? 0 : gateBackoffSeconds }
    var openingSourceAxis: Double { carried + placedOffset }
}

/// Per-epoch axis table keyed by opening segment index (AE#418, AE#448, PR #533, AE#1095).
struct EpochAxisTable: Equatable, Sendable {
    private var epochs: [Int: EpochAxis] = [:]
    var isEmpty: Bool { epochs.isEmpty }

    func keeping(below index: Int) -> EpochAxisTable {
        var kept = EpochAxisTable()
        kept.epochs = epochs.filter { $0.key < index }
        return kept
    }

    mutating func markAdoptedStart(at index: Int) {
        guard epochs[index] == nil, let carried = carried(at: index) else { return }
        epochs[index] = EpochAxis(presented: carried, carried: carried, isRecut: false)
    }

    mutating func record(_ axis: EpochAxis, at index: Int) {
        epochs = epochs.filter { $0.key < index }
        epochs[index] = axis
    }

    func opening(at index: Int) -> EpochAxis? { epochs[index] }

    func carried(at index: Int) -> Double? {
        guard let start = epochs.keys.filter({ $0 <= index }).max() else { return nil }
        return epochs[start]?.carried
    }

    func sourceAxis(at index: Int) -> Double? {
        guard let start = epochs.keys.filter({ $0 <= index }).max(),
              let epoch = epochs[start] else { return nil }
        return start == index ? epoch.openingSourceAxis : epoch.carried
    }
}

extension HLSVideoEngine {

    struct Segment: Equatable, Sendable {
        let startPts: Int64
        let endPts: Int64
        let startSeconds: Double
        let durationSeconds: Double
        var discontinuous: Bool = false
    }

    enum KeyframeSpacing: Equatable {
        case measured(Double)
        case exceedsBudget(Double)
        case singleKeyframeInSource(Double)
        case unknown
    }

    struct VideoFramingNormalization {
        let extradataOverride: [UInt8]?
        let measuredFraming: VideoNALFraming?
        var convertsAnnexBSamples = false
    }

    static let keyframeSpacingScanBudgetSeconds: Double = 30
    static let maxPlanSegments = 200_000
    static let minSegmentDurationSeconds: Double = 1.0
    static let stereoReferenceDisplaysSEIPayloadType = 176

    // MARK: - Cue prewarm & index trustworthiness

    static func cuePrewarmMayRun(hasSegmentedReader: Bool, isSourceSeekable: Bool, isDASHSource: Bool = false) -> Bool {
        !hasSegmentedReader && !isDASHSource && isSourceSeekable
    }

    static func cuePrewarmCanLoadIndex(containerFormatName: String?, isDiscSource: Bool) -> Bool {
        guard !isDiscSource, let name = containerFormatName else { return false }
        return AetherEngine.isMatroska(containerFormat: name)
            || name.lowercased().split(separator: ",").contains { $0.hasPrefix("asf") }
    }

    static func keyframeIndexIsCompleteAtOpen(keyframes: [Int64], videoTimeBase: AVRational,
                                              sourceDurationSeconds: Double) -> Bool {
        keyframeIndexIsTrustworthy(
            keyframes: keyframes, videoTimeBase: videoTimeBase, sourceDurationSeconds: sourceDurationSeconds,
            maxTrailingGapSeconds: 2 * HLSVideoEngine.targetSegmentDuration)
    }

    static func keyframeReachTicks(advance: Int64, keyframes: [Int64], boundaries: [Int64]) -> [Int64] {
        guard advance > 0 else { return [] }
        let sorted = keyframes.sorted()
        return boundaries.map { boundary in
            var low = 0, high = sorted.count
            while low < high {
                let mid = (low + high) / 2
                if sorted[mid] < boundary { low = mid + 1 } else { high = mid }
            }
            guard low > 0 else { return advance }
            let (gap, overflow) = boundary.subtractingReportingOverflow(sorted[low - 1])
            return overflow ? 0 : max(0, min(advance, gap - 1))
        }
    }

    static func finalizedPlan(_ plan: [Segment], minDurationSeconds: Double, keyframeAdvance: Int64,
                              keyframes: [Int64]) -> (plan: [Segment], reach: [Int64]) {
        let collapsed = collapseShortSegments(plan, minDurationSeconds: minDurationSeconds)
        return (collapsed, keyframeReachTicks(advance: keyframeAdvance, keyframes: keyframes, boundaries: collapsed.map(\.startPts)))
    }

    /// Requires >=2 IRAPs covering >=`minCoverageSeconds`, reaching within `maxTrailingGapSeconds` of duration,
    /// with max consecutive gap <=`maxTrustedGapSeconds` (#64, #91, PR #703).
    static func keyframeIndexIsTrustworthy(
        keyframes: [Int64], videoTimeBase: AVRational, sourceDurationSeconds: Double,
        maxTrustedGapSeconds: Double = Swift.max(HLSVideoEngine.targetSegmentDuration * 4, 30),
        minCoverageSeconds: Double = HLSVideoEngine.targetSegmentDuration,
        maxTrailingGapSeconds: Double = 60
    ) -> Bool {
        guard keyframes.count >= 2, sourceDurationSeconds > 0,
              videoTimeBase.num > 0, videoTimeBase.den > 0 else { return false }
        let tb = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        let sorted = keyframes.sorted()
        let coverageSeconds = (Double(sorted[sorted.count - 1]) - Double(sorted[0])) * tb
        guard coverageSeconds >= minCoverageSeconds,
              sourceDurationSeconds - coverageSeconds <= maxTrailingGapSeconds else { return false }
        var largestGap = 0.0
        for i in 1..<sorted.count {
            let g = (Double(sorted[i]) - Double(sorted[i - 1])) * tb
            if g > largestGap { largestGap = g }
        }
        return largestGap <= maxTrustedGapSeconds
    }

    static func uniformStrideSeconds(spacing: KeyframeSpacing) -> Double {
        switch spacing {
        case .measured(let s) where s.isFinite && s > 0,
             .exceedsBudget(let s) where s.isFinite && s > 0,
             .singleKeyframeInSource(let s) where s.isFinite && s > 0:
            return Swift.max(targetSegmentDuration, s)
        default:
            return targetSegmentDuration
        }
    }

    func measureKeyframeSpacing(demuxer: Demuxer, videoStreamIndex: Int32, videoTimeBase: AVRational,
                                fromSeconds: Double) -> KeyframeSpacing {
        let tb = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        guard tb > 0 else { return .unknown }
        let budget = Self.keyframeSpacingScanBudgetSeconds
        demuxer.seek(to: Swift.max(0, fromSeconds))
        var firstKeyframe: Int64? = nil, packetsRead = 0
        while packetsRead < 20_000 {
            guard let pkt = try? demuxer.readPacket() else { break }
            defer { var owned: UnsafeMutablePointer<AVPacket>? = pkt; trackedPacketFree(&owned) }
            packetsRead += 1
            guard pkt.pointee.stream_index == videoStreamIndex else { continue }
            let stamp = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            guard stamp != Int64.min else { continue }
            guard let first = firstKeyframe else {
                if pkt.pointee.flags & AV_PKT_FLAG_KEY != 0 { firstKeyframe = stamp }
                continue
            }
            let elapsed = Double(stamp &- first) * tb
            if pkt.pointee.flags & AV_PKT_FLAG_KEY != 0, elapsed > 0 { return .measured(elapsed) }
            if elapsed > budget { return .exceedsBudget(budget) }
        }
        return firstKeyframe != nil ? .singleKeyframeInSource(budget) : .unknown
    }

    static func planPts(_ base: Int64, plusSeconds seconds: Double, timeBase tb: Double) -> Int64? {
        let ticks = seconds / tb
        guard ticks.isFinite, abs(ticks) < Demuxer.maxPlausibleIndexTicks else { return nil }
        let (pts, overflow) = base.addingReportingOverflow(Int64(ticks))
        return overflow ? nil : pts
    }

    // MARK: - Plan builders

    static func buildUniformSegmentPlan(
        videoTimeBase: AVRational, sourceDurationSeconds: Double,
        startPts0: Int64 = 0, strideSeconds: Double = HLSVideoEngine.targetSegmentDuration
    ) -> [Segment] {
        guard sourceDurationSeconds > 0, sourceDurationSeconds.isFinite else { return [] }
        let tb = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        guard tb > 0 else { return [] }
        var stride = strideSeconds.isFinite && strideSeconds > 0 ? strideSeconds : Self.targetSegmentDuration
        if sourceDurationSeconds / stride > Double(maxPlanSegments) { stride = sourceDurationSeconds / Double(maxPlanSegments) }
        let count = min(maxPlanSegments, max(1, Int(ceil(sourceDurationSeconds / stride))))
        var plan: [Segment] = []
        plan.reserveCapacity(count)
        for i in 0..<count {
            let startSec = Double(i) * stride
            let endSec = i + 1 == count ? sourceDurationSeconds : min(sourceDurationSeconds, Double(i + 1) * stride)
            guard let sPts = planPts(startPts0, plusSeconds: startSec, timeBase: tb),
                  let ePts = planPts(startPts0, plusSeconds: endSec, timeBase: tb) else { return [] }
            plan.append(Segment(startPts: sPts, endPts: ePts, startSeconds: startSec, durationSeconds: max(0.001, endSec - startSec)))
        }
        return plan
    }

    static func segmentedPlanBoundaryBackoff(shortestSegmentSeconds: Double) -> Double {
        shortestSegmentSeconds > 0 ? min(0.5, shortestSegmentSeconds / 2) : 0
    }

    static func coalescedRandomAccessStarts(_ starts: [Double], minimumSeconds: Double) -> [Double] {
        guard starts.first == 0 else { return [] }
        var kept: [Double] = [0]
        for start in starts.dropFirst() where start - kept[kept.count - 1] >= minimumSeconds { kept.append(start) }
        return kept
    }

    static func dashMinimumSegmentSeconds(interleaveLeadSeconds: Double) -> Double {
        Swift.max(targetSegmentDuration, interleaveLeadSeconds + segmentedPlanBoundaryBackoff(shortestSegmentSeconds: .infinity))
    }

    static func buildSegmentedSourcePlan(
        segmentStartsSeconds starts: [Double], videoTimeBase: AVRational,
        sourceDurationSeconds: Double, startPts0: Int64
    ) -> [Segment] {
        guard starts.count >= 2, starts[0] == 0, sourceDurationSeconds > 0,
              videoTimeBase.num > 0, videoTimeBase.den > 0 else { return [] }
        let tb = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        guard tb > 0 else { return [] }
        var shortest = Double.greatestFiniteMagnitude
        for i in 1..<starts.count {
            let span = starts[i] - starts[i - 1]
            guard span > 0 else { return [] }
            shortest = Swift.min(shortest, span)
        }
        let lastStart = starts[starts.count - 1]
        let end = sourceDurationSeconds > lastStart ? sourceDurationSeconds : lastStart + shortest
        let backoff = segmentedPlanBoundaryBackoff(shortestSegmentSeconds: shortest)
        func boundaryPts(_ i: Int) -> Int64? {
            i == 0 ? startPts0 : planPts(startPts0, plusSeconds: starts[i] - backoff, timeBase: tb)
        }
        var plan: [Segment] = []
        plan.reserveCapacity(starts.count)
        for i in 0..<starts.count {
            let endSec = i + 1 < starts.count ? starts[i + 1] : end
            guard let sPts = boundaryPts(i),
                  let ePts = i + 1 < starts.count ? boundaryPts(i + 1) : planPts(startPts0, plusSeconds: end, timeBase: tb)
            else { return [] }
            plan.append(Segment(startPts: sPts, endPts: ePts, startSeconds: starts[i], durationSeconds: Swift.max(0.001, endSec - starts[i])))
        }
        return plan
    }

    static func buildKeyframeSegmentPlan(
        keyframes: [Int64], videoTimeBase: AVRational, sourceDurationSeconds: Double,
        target: Double = HLSVideoEngine.targetSegmentDuration
    ) -> [Segment] {
        guard keyframes.count >= 2 else { return [] }
        let tb = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        guard tb > 0 else { return [] }
        let sorted = keyframes.sorted(), startPts0 = sorted[0]
        guard !sorted[sorted.count - 1].subtractingReportingOverflow(startPts0).overflow else { return [] }
        var plan: [Segment] = []
        plan.reserveCapacity(sorted.count)
        var i = 0, segIdx = 0
        while i < sorted.count {
            let sPts = sorted[i], sSec = Double(sPts - startPts0) * tb, threshold = Double(segIdx + 1) * target
            var j = i + 1
            while j < sorted.count, Double(sorted[j] - startPts0) * tb < threshold { j += 1 }
            let ePts: Int64, eSec: Double
            if j < sorted.count {
                ePts = sorted[j]; eSec = Double(ePts - startPts0) * tb
            } else {
                eSec = sourceDurationSeconds
                guard let finalEndPts = planPts(startPts0, plusSeconds: sourceDurationSeconds, timeBase: tb) else { return [] }
                ePts = finalEndPts
            }
            plan.append(Segment(startPts: sPts, endPts: ePts, startSeconds: sSec, durationSeconds: max(0.001, eSec - sSec)))
            i = j; segIdx += 1
        }
        return plan
    }

    /// `count` segments of `targetSegmentDuration`, counted in this plan's own segments. Windows are set in the former,
    /// so they keep their length in seconds on a plan with shorter segments.
    static func plannedSegments(covering count: Int, plan: [Segment], durationSeconds: Double) -> Int {
        guard !plan.isEmpty, durationSeconds > 0 else { return count }
        let average = durationSeconds / Double(plan.count)
        return max(count, Int((Double(count) * targetSegmentDuration / average).rounded(.up)))
    }

    static func peakSegmentBitrate(plan: [Segment], keyframeBytePositions: [Int64: Int64]) -> Int64? {
        guard plan.count > 1 else { return nil }
        var peak: Double = 0
        for segment in plan.dropLast() {
            guard let start = keyframeBytePositions[segment.startPts], start >= 0,
                  let end = keyframeBytePositions[segment.endPts], end > start,
                  segment.durationSeconds > 0 else { return nil }
            peak = max(peak, Double(end - start) * 8 / segment.durationSeconds)
        }
        return peak > 0 && peak < Double(Int64.max) ? Int64(peak) : nil
    }

    /// The most bytes the plan ever needs to hold one segment, the one on screen, and `seconds` after it. Segment
    /// sizes come from the index. One it does not place counts as half again its length at the average rate. Nil when
    /// that is not known either.
    static func busiestStretchBytes(plan: [Segment], seconds: Double, keyframeBytePositions: [Int64: Int64], sourceBytes: Int64?,
                                    averageBitrate: Int64) -> Int? {
        var sizes: [Double] = []
        for segment in plan {
            if let start = keyframeBytePositions[segment.startPts],
               let end = keyframeBytePositions[segment.endPts] ?? (segment.endPts == plan.last?.endPts ? sourceBytes : nil),
               start >= 0, end > start {
                sizes.append(Double(end - start))
            } else if averageBitrate > 0 {
                sizes.append(Double(averageBitrate) / 8 * segment.durationSeconds * 1.5)
            } else { return nil }
        }
        guard !sizes.isEmpty else { return nil }
        var busiest = 0.0, held = 0.0, ahead = 0.0, next = 0
        for index in plan.indices {
            if next == index { held += sizes[index]; next += 1 } else { ahead -= plan[index].durationSeconds }
            while next < plan.count, ahead < seconds { held += sizes[next]; ahead += plan[next].durationSeconds; next += 1 }
            busiest = max(busiest, held)
            held -= sizes[index]
        }
        return Int(min(busiest, Double(Int.max / 2)))
    }

    static func collapseShortSegments(_ plan: [Segment], minDurationSeconds: Double) -> [Segment] {
        guard plan.count > 1, minDurationSeconds > 0 else { return plan }
        func merge(_ a: Segment, _ b: Segment) -> Segment {
            Segment(startPts: a.startPts, endPts: b.endPts, startSeconds: a.startSeconds,
                    durationSeconds: a.durationSeconds + b.durationSeconds, discontinuous: a.discontinuous)
        }
        var out: [Segment] = []
        out.reserveCapacity(plan.count)
        for seg in plan {
            if seg.durationSeconds < minDurationSeconds, let last = out.last { out[out.count - 1] = merge(last, seg) }
            else { out.append(seg) }
        }
        if out.count > 1, out[0].durationSeconds < minDurationSeconds { out[1] = merge(out[0], out[1]); out.removeFirst() }
        if out.count > 1, let tail = out.last, tail.durationSeconds < Self.targetSegmentDuration {
            out[out.count - 2] = merge(out[out.count - 2], tail); out.removeLast()
        }
        return out
    }

    // MARK: - Config record normalization & framing probe

    static func configRecordNeedsInBandRebuild(_ extradata: UnsafePointer<UInt8>, size: Int) -> Bool {
        size >= 23 && extradata[0] == 1 && extradata[22] == 0 && (Int(extradata[21] & 0x03) + 1) == 4
    }

    func rebuildHEVCExtradataWithInBandParameterSets(
        demuxer: Demuxer, videoStreamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>, rewindBeforeScan: Bool = true
    ) -> [UInt8]? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              let extradata = codecpar.pointee.extradata,
              Self.configRecordNeedsInBandRebuild(extradata, size: Int(codecpar.pointee.extradata_size)) else { return nil }
        var sets = VideoConfigRecord.HEVCParameterSets(), packetsScanned = 0
        scanSourceHead(demuxer: demuxer, rewind: rewindBeforeScan, readBudget: 512) { pkt in
            guard pkt.pointee.stream_index == videoStreamIndex else { return false }
            packetsScanned += 1
            if let data = pkt.pointee.data { sets.collect(from: data, size: Int(pkt.pointee.size), naluLengthSize: 4) }
            return sets.isComplete || packetsScanned >= 16
        }
        guard let vps = sets.vps, let sps = sets.sps, let pps = sets.pps else {
            EngineLog.emitLazy("[HLSVideoEngine] in-band parameter-set scan found none: packets=\(packetsScanned) vps=\(sets.vps != nil) sps=\(sets.sps != nil) pps=\(sets.pps != nil)", category: .session)
            return nil
        }
        return VideoConfigRecord.hevcRecord(header: extradata, vps: vps, sps: sps, pps: pps)
    }

    func rebuildH264ExtradataWithInBandParameterSets(
        demuxer: Demuxer, videoStreamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>, rewindBeforeScan: Bool = true
    ) -> [UInt8]? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_H264,
              let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 else { return nil }
        let source = Array(UnsafeBufferPointer(start: extradata, count: Int(codecpar.pointee.extradata_size)))
        guard VideoConfigRecord.avcRecordNeedsInBandRebuild(source),
              let naluLengthSize = VideoConfigRecord.avcNALULengthSize(source) else { return nil }
        var sets = VideoConfigRecord.H264ParameterSets(), packetsScanned = 0
        scanSourceHead(demuxer: demuxer, rewind: rewindBeforeScan, readBudget: 512) { pkt in
            guard pkt.pointee.stream_index == videoStreamIndex else { return false }
            packetsScanned += 1
            if let data = pkt.pointee.data { sets.collect(from: data, size: Int(pkt.pointee.size), naluLengthSize: naluLengthSize) }
            return sets.isComplete || packetsScanned >= 16
        }
        guard let sps = sets.sps, let pps = sets.pps else {
            EngineLog.emitLazy("[HLSVideoEngine] in-band H.264 parameter-set scan found none: packets=\(packetsScanned) sps=\(sets.sps != nil) pps=\(sets.pps != nil)", category: .session)
            return nil
        }
        return VideoConfigRecord.avcRecord(sps: sps, pps: pps, naluLengthSize: naluLengthSize,
                                           width: codecpar.pointee.width, height: codecpar.pointee.height)
    }

    func scanSourceHead(demuxer: Demuxer, rewind: Bool, readBudget: Int,
                        _ inspect: (UnsafeMutablePointer<AVPacket>) -> Bool) {
        guard demuxer.isSourceSeekable else {
            try? demuxer.peekPackets(maxPackets: readBudget, inspect)
            return
        }
        if rewind { demuxer.seek(to: 0) }
        var packetsRead = 0
        while packetsRead < readBudget {
            guard let pkt = try? demuxer.readPacket() else { break }
            defer { var owned: UnsafeMutablePointer<AVPacket>? = pkt; trackedPacketFree(&owned) }
            packetsRead += 1
            if inspect(pkt) { break }
        }
    }

    func normalizeVideoFraming(
        demuxer: Demuxer, videoStreamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>, isLive: Bool
    ) -> VideoFramingNormalization {
        let codecID = codecpar.pointee.codec_id
        guard VideoConfigRecord.muxerWillReformatPackets(
            codecID: codecID, extradata: codecpar.pointee.extradata.map { UnsafePointer($0) },
            size: Int(codecpar.pointee.extradata_size))
        else { return VideoFramingNormalization(extradataOverride: nil, measuredFraming: nil) }
        guard !isLive else { return VideoFramingNormalization(extradataOverride: nil, measuredFraming: .annexB) }

        let framing = probeVideoNALFraming(demuxer: demuxer, videoStreamIndex: videoStreamIndex)
        let source = codecpar.pointee.extradata.map {
            [UInt8](UnsafeBufferPointer(start: $0, count: Int(codecpar.pointee.extradata_size)))
        } ?? []
        guard case .lengthPrefixed = framing else {
            let canonical = codecID == AV_CODEC_ID_HEVC ? VideoConfigRecord.canonicalizeAnnexBHEVCConfigRecord(source) : nil
            if codecID == AV_CODEC_ID_HEVC, case .annexB? = framing,
               let record = VideoConfigRecord.fromAnnexB(canonical ?? source, codecID: codecID,
                                                         width: codecpar.pointee.width, height: codecpar.pointee.height) {
                EngineLog.emitLazy("[HLSVideoEngine] #365 HEVC on Annex-B packets: the muxer gets a length-prefixed record (\(source.count) B → \(record.count) B) and converts the samples itself, keeping their in-band parameter sets", category: .session)
                return VideoFramingNormalization(extradataOverride: record, measuredFraming: framing, convertsAnnexBSamples: true)
            }
            EngineLog.emitLazy("[HLSVideoEngine] #365 the muxer will reformat this track's samples and the packets are \(framing == nil ? "not conclusively framed" : "Annex B"); the muxer builds the config record itself out of \(source.count) B of Annex B [\(VideoConfigRecord.annexBNALSummary(source))]"
                + (canonical.map { ", dropped the non-parameter-set NALs before it does (→ \($0.count) B, AE#187)" } ?? ", nothing to drop"),
                category: .session)
            return VideoFramingNormalization(extradataOverride: canonical, measuredFraming: framing)
        }
        guard let record = VideoConfigRecord.fromAnnexB(source, codecID: codecID,
                                                        width: codecpar.pointee.width, height: codecpar.pointee.height) else {
            EngineLog.emitLazy("[HLSVideoEngine] #365 Annex-B config record on a length-prefixed source, but no config record could be built from it (\(source.count) B); the muxer will empty the video samples", category: .session)
            return VideoFramingNormalization(extradataOverride: nil, measuredFraming: framing)
        }
        EngineLog.emitLazy("[HLSVideoEngine] #365 converted the Annex-B config record to a length-prefixed one: \(source.count) B → \(record.count) B; source packets are length-prefixed, so the muxer must not run its Annex-B converter over them", category: .session)
        return VideoFramingNormalization(extradataOverride: record, measuredFraming: framing)
    }

    func probeVideoNALFraming(demuxer: Demuxer, videoStreamIndex: Int32,
                              packetBudget: Int = 4, readBudget: Int = 512) -> VideoNALFraming? {
        var lengthPrefixed = 0, annexB = 0, inspected = 0
        scanSourceHead(demuxer: demuxer, rewind: true, readBudget: readBudget) { pkt in
            guard pkt.pointee.stream_index == videoStreamIndex, let data = pkt.pointee.data, pkt.pointee.size > 4 else { return false }
            inspected += 1
            let size = Int(pkt.pointee.size)
            if VideoConfigRecord.walksAsLengthPrefixed(data, size: size) { lengthPrefixed += 1 }
            else if VideoConfigRecord.startsWithStartCode(data, size: size) { annexB += 1 }
            return inspected >= packetBudget
        }
        let framing: VideoNALFraming? = (lengthPrefixed > 0 && annexB == 0) ? .lengthPrefixed(size: 4)
            : (annexB > 0 && lengthPrefixed == 0) ? .annexB : nil
        EngineLog.emitLazy("[HLSVideoEngine] video NAL framing probe: inspected=\(inspected) lengthPrefixed=\(lengthPrefixed) annexB=\(annexB) → \(framing.map { "\($0)" } ?? "inconclusive")", category: .session)
        return framing
    }

    /// Strips non-parameter-set NAL arrays from `hvcC` (AE#187), keeping `keepingSEIPayloadTypes` (MV-HEVC).
    static func canonicalizeHEVCConfigRecord(_ extradata: [UInt8], keepingSEIPayloadTypes: Set<Int> = []) -> [UInt8]? {
        guard extradata.count >= 23, extradata[0] == 1 else { return nil }
        let numOfArrays = Int(extradata[22])
        guard numOfArrays > 0 else { return nil }
        var arrays: [(type: Int, range: Range<Int>)] = [], offset = 23
        for _ in 0..<numOfArrays {
            let arrayStart = offset
            guard offset + 3 <= extradata.count else { return nil }
            let nalType = Int(extradata[offset]) & 0x3F
            let numNalus = (Int(extradata[offset + 1]) << 8) | Int(extradata[offset + 2])
            offset += 3
            for _ in 0..<numNalus {
                guard offset + 2 <= extradata.count else { return nil }
                offset += 2 + ((Int(extradata[offset]) << 8) | Int(extradata[offset + 1]))
                guard offset <= extradata.count else { return nil }
            }
            arrays.append((nalType, arrayStart..<offset))
        }
        var kept: [[UInt8]] = arrays.filter { $0.type == 32 || $0.type == 33 || $0.type == 34 }.map { Array(extradata[$0.range]) }
        var keptSEI: [[UInt8]] = []
        for array in arrays where array.type == 39 && !keepingSEIPayloadTypes.isEmpty {
            var o = array.range.lowerBound + 3
            while o + 2 <= array.range.upperBound {
                let len = (Int(extradata[o]) << 8) | Int(extradata[o + 1])
                let nal = Array(extradata[(o + 2)..<(o + 2 + len)])
                if let type = Self.firstSEIPayloadType(nal), keepingSEIPayloadTypes.contains(type) { keptSEI.append(nal) }
                o += 2 + len
            }
        }
        if !keptSEI.isEmpty {
            var array: [UInt8] = [0x80 | 39, UInt8(keptSEI.count >> 8), UInt8(keptSEI.count & 0xFF)]
            for nal in keptSEI { array += [UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)] + nal }
            kept.append(array)
        }
        let keptBytes = kept.reduce(0) { $0 + $1.count }
        guard keptBytes < extradata.count - 23 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(23 + keptBytes)
        out.append(contentsOf: extradata[0..<22])
        out.append(UInt8(kept.count))
        for array in kept { out.append(contentsOf: array) }
        return out
    }

    static func firstSEIPayloadType(_ nal: [UInt8]) -> Int? {
        guard nal.count >= 3 else { return nil }
        let nalType = (Int(nal[0]) >> 1) & 0x3F
        guard nalType == 39 || nalType == 40 else { return nil }
        var type = 0, i = 2
        while i < nal.count, nal[i] == 0xFF { type += 255; i += 1 }
        return i < nal.count ? type + Int(nal[i]) : nil
    }

    static func prepareAACForFMP4(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_AAC,
              codecpar.pointee.extradata == nil || codecpar.pointee.extradata_size == 0 else { return false }
        let freqs: [Int32] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        guard let freqIdx = freqs.firstIndex(of: codecpar.pointee.sample_rate) else { return false }
        let channels = max(1, Int(codecpar.pointee.ch_layout.nb_channels))
        let chanConfig: Int
        switch channels {
        case 1...6: chanConfig = channels
        case 8: chanConfig = 7
        default: return false
        }
        let p = Int(codecpar.pointee.profile)
        let aot = (0...3).contains(p) ? p + 1 : 2
        let asc: [UInt8] = [UInt8((aot << 3) | (freqIdx >> 1)), UInt8(((freqIdx & 1) << 7) | (chanConfig << 3))]
        guard VideoConfigRecord.installExtradata(codecpar, asc) else { return false }
        codecpar.pointee.codec_tag = 0
        return true
    }

    static func aacRequiresBridge(profile: Int32, frameSize: Int32, hasASC: Bool) -> Bool {
        !hasASC && (profile == 4 || profile == 28 || frameSize == 2048)
    }

    /// Strips a zero-sample 12-byte `sdtp` box from the video track's `stbl` (AE#187).
    static func stripEmptyVideoSampleDependencyBox(fromInit initBytes: [UInt8]) -> [UInt8]? {
        guard initBytes.count >= 8,
              let moov = MP4BoxReader.firstChild("moov", in: initBytes, allowLargeSize: false) else { return nil }
        for trak in MP4BoxReader.children(in: initBytes, range: moov.payload, allowLargeSize: false) where trak.type == "trak" {
            guard let mdia = MP4BoxReader.firstChild("mdia", in: initBytes, range: trak.payload, allowLargeSize: false),
                  let hdlr = MP4BoxReader.firstChild("hdlr", in: initBytes, range: mdia.payload, allowLargeSize: false),
                  MP4BoxReader.fourCC(initBytes, at: hdlr.bodyStart + 8) == "vide",
                  let minf = MP4BoxReader.firstChild("minf", in: initBytes, range: mdia.payload, allowLargeSize: false),
                  let stbl = MP4BoxReader.firstChild("stbl", in: initBytes, range: minf.payload, allowLargeSize: false),
                  let sdtp = MP4BoxReader.children(in: initBytes, range: stbl.payload, allowLargeSize: false)
                      .first(where: { $0.type == "sdtp" && ($0.end - $0.start) == 12 })
            else { continue }
            return [UInt8](MP4BoxReader.splice(
                initBytes, replacing: sdtp.start..<sdtp.end, with: [],
                ancestorStarts: [stbl.start, minf.start, mdia.start, trak.start, moov.start]))
        }
        return nil
    }
}
