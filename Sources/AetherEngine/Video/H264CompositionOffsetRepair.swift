import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Shared demuxer contract for H.264/HEVC broken-timestamp repair sessions (#409, #511, #699).
/// Compiled standalone by `Scripts/test-h264-partial-composition-runtime.sh`.
protocol H264TimestampRepairSession: AnyObject {
    var isDecided: Bool { get }
    var decodeTimestampOffset: Int64? { get }
    var keyframeAdvanceTicks: Int64 { get }
    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool
    func dequeue() -> UnsafeMutablePointer<AVPacket>?
    func enqueueFront(_ packet: UnsafeMutablePointer<AVPacket>)
    func endOfStream()
    func noteSeek()
}

private func checkedAdd(_ a: Int64, _ b: Int64) -> Int64? { let (v, o) = a.addingReportingOverflow(b); return o ? nil : v }
private func checkedSub(_ a: Int64, _ b: Int64) -> Int64? { let (v, o) = a.subtractingReportingOverflow(b); return o ? nil : v }
private func checkedMul(_ a: Int64, _ b: Int64) -> Int64? { let (v, o) = a.multipliedReportingOverflow(by: b); return o ? nil : v }
private func isKeyPacket(_ p: UnsafeMutablePointer<AVPacket>) -> Bool { (p.pointee.flags & AV_PKT_FLAG_KEY) != 0 }

/// Amortized O(1) FIFO queue of owned `AVPacket` pointers with byte accounting, shared by all
/// three H.264/HEVC timestamp repair sessions.
struct HeldPacketQueue<Meta> {
    struct Item { let packet: UnsafeMutablePointer<AVPacket>; var meta: Meta }
    private(set) var storage: [Item] = []
    private(set) var head = 0, bytes = 0
    var count: Int { storage.count - head }
    var isEmpty: Bool { head >= storage.count }
    var first: Item? { head < storage.count ? storage[head] : nil }
    var liveIndices: Range<Int> { head..<storage.count }
    subscript(index: Int) -> Item { get { storage[index] } set { storage[index] = newValue } }

    mutating func append(_ packet: UnsafeMutablePointer<AVPacket>, meta: Meta) {
        storage.append(Item(packet: packet, meta: meta)); bytes += Int(max(0, packet.pointee.size))
    }
    mutating func prepend(_ packet: UnsafeMutablePointer<AVPacket>, meta: Meta) {
        let item = Item(packet: packet, meta: meta)
        if head > 0 { head -= 1; storage[head] = item } else { storage.insert(item, at: 0) }
        bytes += Int(max(0, packet.pointee.size))
    }
    mutating func popFirst() -> Item? {
        guard head < storage.count else { return nil }
        let item = storage[head]; head += 1; bytes -= Int(max(0, item.packet.pointee.size))
        if head == storage.count { storage.removeAll(keepingCapacity: true); head = 0; bytes = 0 }
        else if head >= 64, head * 2 >= storage.count { storage.removeFirst(head); head = 0 }
        return item
    }
    mutating func drainPackets(into dst: inout HeldPacketQueue<Void>) {
        for i in head..<storage.count { dst.append(storage[i].packet, meta: ()) }
        storage.removeAll(keepingCapacity: true); head = 0; bytes = 0
    }
    mutating func detachAll() -> ArraySlice<Item> {
        let slice = storage[head...]; storage = []; head = 0; bytes = 0; return slice
    }
    mutating func freeAll() {
        for i in head..<storage.count { var owned: UnsafeMutablePointer<AVPacket>? = storage[i].packet; trackedPacketFree(&owned) }
        storage.removeAll(keepingCapacity: true); head = 0; bytes = 0
    }
}

/// Repairs ISO-BMFF H.264/HEVC streams missing `ctts` (`PTS == DTS` with reordered POCs) (#409, #699).
enum H264CompositionOffsetRepair {
    struct Sample: Equatable, Sendable {
        var dts: Int64, pts: Int64, pictureOrderCount: Int64, isKeyframe: Bool
        init(dts: Int64, pts: Int64, pictureOrderCount: Int64, isKeyframe: Bool) {
            self.dts = dts; self.pts = pts; self.pictureOrderCount = pictureOrderCount; self.isKeyframe = isKeyframe
        }
        init(packet: UnsafeMutablePointer<AVPacket>, poc: Int64?) {
            self.init(dts: packet.pointee.dts, pts: packet.pointee.pts, pictureOrderCount: poc ?? -1, isKeyframe: isKeyPacket(packet))
        }
    }

    struct Cadence: Equatable, Sendable {
        let numerator: Int64, denominator: Int64
        init?(numerator: Int64, denominator: Int64) {
            guard numerator > 0, denominator > 0 else { return nil }
            let d = H264CompositionOffsetRepair.greatestCommonDivisor(numerator, denominator)
            self.numerator = numerator / d; self.denominator = denominator / d
        }
        var wholeTicks: Int64 { numerator / denominator }
        func timestamp(at ordinal: Int64) -> Int64? { Self.roundedQuotient(ordinal, times: numerator, dividedBy: denominator) }
        func ordinal(at timestamp: Int64) -> Int64? { Self.roundedQuotient(timestamp, times: denominator, dividedBy: numerator) }

        private static func roundedQuotient(_ value: Int64, times factor: Int64, dividedBy divisor: Int64) -> Int64? {
            guard value != Int64.min, factor > 0, divisor > 0 else { return nil }
            let neg = value < 0, prod = UInt64(neg ? -value : value).multipliedFullWidth(by: UInt64(factor))
            guard prod.high < UInt64(divisor) else { return nil }
            let div = UInt64(divisor).dividingFullWidth(prod)
            var q = div.quotient
            if div.remainder * 2 >= UInt64(divisor) {
                let (r, ovf) = q.addingReportingOverflow(1); guard !ovf else { return nil }; q = r
            }
            guard q <= UInt64(Int64.max) else { return nil }
            return neg ? -Int64(q) : Int64(q)
        }
    }

    struct Plan: Equatable, Sendable {
        var step: Int64, decodeLead: Int64, shift: Int64, pocStep: Int64
        var cadence: Cadence? = nil
        var latticeOrigin: Int64 = 0, ladderPhase: Int64 = 0, ladderOrdinalOffset: Int64 = 0
        var synthesizesDecodeLadder = false
        var pictureCadence: Cadence? = nil
        var decodeLeadPictures: Int64 = 0

        var keyframeAdvanceLimit: Int64 {
            guard synthesizesDecodeLadder, let pics = checkedMul(step, 2),
                  let lim = checkedAdd(decodeLead, pics), let tot = checkedAdd(lim, step / 2) else { return 0 }
            return tot
        }
        func pictureOffset(_ ordinal: Int64) -> Int64? { pictureCadence?.timestamp(at: ordinal) ?? checkedMul(ordinal, step) }
        func presentationTimestamp(ordinal: Int64) -> Int64? {
            guard let cadence, let p1 = checkedAdd(ordinal, ladderPhase), let p2 = checkedAdd(p1, ladderOrdinalOffset),
                  let off = cadence.timestamp(at: p2) else { return nil }
            return checkedAdd(latticeOrigin, off)
        }
        func presentationOrdinal(ladderTimestamp: Int64) -> Int64? {
            guard let cadence, let off = checkedSub(ladderTimestamp, latticeOrigin),
                  let ord = cadence.ordinal(at: off), cadence.timestamp(at: ord) == off else { return nil }
            return checkedSub(ord, ladderPhase)
        }
    }

    enum Verdict: Equatable, Sendable { case healthy, inconclusive(String), repair(Plan) }
    enum POCValidation { case valid(pocStep: Int64, ranks: [Int64]), invalid(String) }

    static let sampleTarget = 12, extendedSampleTarget = 48, landingEnvelopePictures = 8
    static let minimumSamples = 9, sampleByteBudget = 8 << 20, heldPacketCeiling = 96
    static let maximumNominalShiftPictures: Int64 = 16
    static let standardFrameRates: [(num: Int64, den: Int64)] =
        (1...240).map { (Int64($0), 1) } + [24, 30, 48, 60, 120, 240].map { (Int64($0) * 1000, 1001) }

    static func presentationShift(streamStartTime: Int64, ladderStart: Int64, decodeLead: Int64) -> Int64 {
        guard streamStartTime != Int64.min, ladderStart != Int64.min, decodeLead > 0,
              let raw = checkedSub(streamStartTime, ladderStart) else { return 0 }
        return min(max(raw, 0), decodeLead)
    }

    static func validatePOCWindow(samples: [Sample], videoDelay: Int, allowContiguousPrefix: Bool, rankWord: String = "index") -> POCValidation {
        var regressed = false, pocStep: Int64 = 0
        for i in samples.indices {
            let poc = samples[i].pictureOrderCount
            if i > 0, poc < samples[i - 1].pictureOrderCount { regressed = true }
            if poc < 0 { return .invalid("negative picture order count") }
            if poc > 0 { pocStep = greatestCommonDivisor(pocStep, poc) }
        }
        guard regressed else { return .invalid("picture order never regresses") }
        guard pocStep > 0 else { return .invalid("picture order does not advance") }
        var ranks: [Int64] = []; ranks.reserveCapacity(samples.count)
        var seen = Set<Int64>(minimumCapacity: samples.count), minRank = Int64.max, maxRank = Int64.min
        for s in samples {
            guard s.pictureOrderCount % pocStep == 0 else { return .invalid("picture order is not a multiple of its step") }
            let rank = s.pictureOrderCount / pocStep
            guard seen.insert(rank).inserted else { return .invalid("two pictures share display \(rankWord) \(rank)") }
            ranks.append(rank); if rank < minRank { minRank = rank }; if rank > maxRank { maxRank = rank }
        }
        guard maxRank - minRank + 1 <= Int64(samples.count + videoDelay + 1) || (allowContiguousPrefix && hasContiguousPrefix(ranks)) else {
            return .invalid("display \(rankWord == "index" ? "indices" : "ranks") do not fill the sampled window")
        }
        return .valid(pocStep: pocStep, ranks: ranks)
    }

    static func classify(samples: [Sample], videoDelay: Int, streamStartTime: Int64, ladderStart: Int64,
                         nominalStep: Int64? = nil, rateCadence: Cadence? = nil) -> Verdict {
        guard videoDelay > 0, videoDelay <= 16 else { return .inconclusive("reorder delay \(videoDelay) outside 1...16") }
        if samples.contains(where: { $0.pts != Int64.min && $0.dts != Int64.min && $0.pts != $0.dts }) { return .healthy }
        guard samples.count >= minimumSamples else { return .inconclusive("only \(samples.count) sampled pictures") }
        guard samples.allSatisfy({ $0.dts != Int64.min && $0.pts == $0.dts }) else { return .inconclusive("timestamps are not uniformly PTS == DTS") }
        guard let first = samples.first, first.isKeyframe, first.pictureOrderCount == 0 else { return .inconclusive("sample does not start on a picture-order origin") }
        var deltas: [Int64] = []; deltas.reserveCapacity(samples.count - 1)
        var shortest = Int64.max, longest = Int64.min
        for i in 1..<samples.count {
            guard let d = checkedSub(samples[i].dts, samples[i - 1].dts), d > 0 else { return .inconclusive("decode timestamps do not advance") }
            deltas.append(d); if d < shortest { shortest = d }; if d > longest { longest = d }
        }
        var cadence: Cadence? = nil, step = shortest, synthesizes = false
        if shortest != longest {
            if longest - shortest == 1, let q = quantizedCadence(deltas: deltas), let r = q.timestamp(at: 1) { cadence = q; step = r }
            else if let nominalStep, nominalLadderFits(samples: samples, step: nominalStep, videoDelay: videoDelay) { step = nominalStep; synthesizes = true }
            else { return .inconclusive("decode ladder is not uniform") }
        }
        guard step > 0 else { return .inconclusive("no ladder step") }
        let pocStep: Int64
        switch validatePOCWindow(samples: samples, videoDelay: videoDelay, allowContiguousPrefix: true) {
        case .invalid(let reason): return .inconclusive(reason)
        case .valid(let measured, _): pocStep = measured
        }
        var pictureCadence: Cadence? = nil
        if synthesizes {
            if let measured = anchorStep(samples: samples, pocStep: pocStep) { step = measured; pictureCadence = Cadence(numerator: measured, denominator: 1) }
            else if let rateCadence, let r = rateCadence.timestamp(at: 1), r >= 2 { step = r; pictureCadence = rateCadence }
            else { return .inconclusive("anchors do not agree on a step") }
        }
        let ladderOrigin = ladderStart == Int64.min ? (samples.first?.dts ?? Int64.min) : ladderStart
        let decodeLead: Int64
        if let cadence {
            guard let head = cadence.timestamp(at: -Int64(videoDelay)), head < 0 else { return .inconclusive("cadence does not describe a reorder head") }
            decodeLead = -head
        } else if let pictureCadence {
            guard let lead = pictureCadence.timestamp(at: Int64(videoDelay)) else { return .inconclusive("reorder head does not fit the timeline") }
            decodeLead = lead
        } else {
            guard let lead = checkedMul(Int64(videoDelay), step) else { return .inconclusive("reorder head does not fit the timeline") }
            decodeLead = lead
        }
        guard decodeLead > 0 else { return .inconclusive("no decode lead") }
        let shift = synthesizes
            ? nominalShift(streamStartTime: streamStartTime, ladderStart: ladderOrigin, step: step)
            : presentationShift(streamStartTime: streamStartTime, ladderStart: ladderOrigin, decodeLead: decodeLead)
        var latticeOrigin: Int64 = 0, ladderPhase: Int64 = 0, ladderOrdinalOffset: Int64 = 0
        if let cadence {
            guard let fit = latticeFit(samples: samples, cadence: cadence) else {
                return .inconclusive("ladder does not follow one \(cadence.numerator)/\(cadence.denominator) phase")
            }
            ladderPhase = fit.phase; latticeOrigin = fit.origin
            guard let align = (0...Int64(videoDelay)).first(where: { cadence.timestamp(at: -$0).map { -$0 } == shift }) else {
                return .inconclusive("reorder head is not a whole number of pictures")
            }
            ladderOrdinalOffset = align
        }
        return .repair(Plan(
            step: step, decodeLead: decodeLead, shift: shift, pocStep: pocStep, cadence: cadence,
            latticeOrigin: latticeOrigin, ladderPhase: ladderPhase, ladderOrdinalOffset: ladderOrdinalOffset,
            synthesizesDecodeLadder: synthesizes, pictureCadence: pictureCadence,
            decodeLeadPictures: synthesizes ? Int64(videoDelay) : 0
        ))
    }

    static func nominalFrameStep(frameRate: AVRational, timeBase: AVRational) -> Int64? {
        guard frameRate.num > 0, frameRate.den > 0, timeBase.num > 0, timeBase.den > 0 else { return nil }
        let ticks = (Double(timeBase.den) * Double(frameRate.den)) / (Double(timeBase.num) * Double(frameRate.num))
        return ticks.isFinite && ticks >= 2 && ticks < Double(Int64.max / 4) ? Int64(ticks.rounded()) : nil
    }
    private static func nearestStandardCadence(to targetTicks: Double, timeBase: AVRational, toleranceDivisor: Double, refuseTies: Bool) -> Cadence? {
        var best: (num: Int64, den: Int64)? = nil, bestDist = Double.infinity, tied = false
        for rate in standardFrameRates {
            let d = abs(Double(timeBase.den) * Double(rate.den) / (Double(timeBase.num) * Double(rate.num)) - targetTicks)
            if d < bestDist { bestDist = d; best = rate; tied = false } else if d == bestDist { tied = true }
        }
        guard let best, (!refuseTies || !tied), bestDist * toleranceDivisor <= targetTicks else { return nil }
        return pictureCadence(rate: best, timeBase: timeBase)
    }
    static func standardFrameCadence(near estimate: Int64, timeBase: AVRational) -> Cadence? {
        guard estimate >= 2, timeBase.num > 0, timeBase.den > 0 else { return nil }
        return nearestStandardCadence(to: Double(estimate), timeBase: timeBase, toleranceDivisor: 100, refuseTies: true)
    }
    static func rateCadence(bitstreamRate: AVRational?, estimate: Int64, timeBase: AVRational) -> Cadence? {
        guard timeBase.num > 0, timeBase.den > 0 else { return nil }
        if let rate = bitstreamRate, rate.num > 0, rate.den > 0,
           let stated = pictureCadence(rate: (Int64(rate.num), Int64(rate.den)), timeBase: timeBase) {
            let ticks = Double(stated.numerator) / Double(stated.denominator)
            if abs(ticks - Double(estimate)) * 100 <= Double(estimate) {
                return nearestStandardCadence(to: ticks, timeBase: timeBase, toleranceDivisor: 10_000, refuseTies: false) ?? stated
            }
        }
        return standardFrameCadence(near: estimate, timeBase: timeBase)
    }
    static func pictureCadence(rate: (num: Int64, den: Int64), timeBase: AVRational) -> Cadence? {
        guard let num = checkedMul(Int64(timeBase.den), rate.den), let den = checkedMul(Int64(timeBase.num), rate.num),
              let c = Cadence(numerator: num, denominator: den), c.wholeTicks >= 2 else { return nil }
        return c
    }
    static func nominalLadderFits(samples: [Sample], step: Int64, videoDelay: Int) -> Bool {
        guard step >= 2, let first = samples.first?.dts, let last = samples.last?.dts, last > first else { return false }
        let pics = Int64(samples.count - 1), slack = Int64(videoDelay + 2)
        guard let span = checkedSub(last, first), let low = checkedMul(max(0, pics - slack), step),
              let high = checkedMul(pics + slack, step) else { return false }
        return span >= low - pics && span <= high + pics
    }
    static func anchorStep(samples: [Sample], pocStep: Int64) -> Int64? {
        guard pocStep > 0, let first = samples.first, first.pictureOrderCount == 0 else { return nil }
        var anchors: [(index: Int64, offset: Int64)] = [], latest: Int64 = 0
        for s in samples.dropFirst() where s.pictureOrderCount > latest {
            latest = s.pictureOrderCount
            guard let off = checkedSub(s.dts, first.dts), off > 0, s.pictureOrderCount % pocStep == 0 else { return nil }
            anchors.append((s.pictureOrderCount / pocStep, off))
        }
        guard let far = anchors.last, far.index > 0 else { return nil }
        let step = (far.offset + far.index / 2) / far.index
        guard step >= 2 else { return nil }
        for a in anchors { guard let exp = checkedMul(a.index, step), abs(a.offset - exp) <= a.index + 1 else { return nil } }
        return step
    }
    static func nominalShift(streamStartTime: Int64, ladderStart: Int64, step: Int64) -> Int64 {
        guard streamStartTime != Int64.min, ladderStart != Int64.min,
              let raw = checkedSub(streamStartTime, ladderStart), let lim = checkedMul(maximumNominalShiftPictures, step) else { return 0 }
        return min(max(raw, 0), lim)
    }
    static func hasContiguousPrefix(_ indices: [Int64]) -> Bool {
        guard var low = indices.first else { return false }
        var high = low
        for (i, v) in indices.enumerated() {
            if v < low { low = v } else if v > high { high = v }
            if i + 1 >= minimumSamples, high - low == Int64(i) { return true }
        }
        return false
    }
    static func latticeFit(samples: [Sample], cadence: Cadence) -> (phase: Int64, origin: Int64)? {
        guard let head = samples.first?.dts else { return nil }
        var found: (phase: Int64, origin: Int64)? = nil
        for phase in 0..<cadence.denominator {
            guard let headOff = cadence.timestamp(at: phase), let origin = checkedSub(head, headOff) else { continue }
            var fits = true
            for (i, s) in samples.enumerated() {
                guard let ord = checkedAdd(phase, Int64(i)), let off = cadence.timestamp(at: ord),
                      let pred = checkedAdd(origin, off), pred == s.dts else { fits = false; break }
            }
            if fits { guard found == nil else { return nil }; found = (phase, origin) }
        }
        return found
    }
    static func quantizedCadence(deltas: [Int64]) -> Cadence? {
        guard deltas.count >= 4 else { return nil }
        for period in 2...(deltas.count / 2) {
            guard deltas.indices.allSatisfy({ deltas[$0] == deltas[$0 % period] }) else { continue }
            var ticks: Int64 = 0
            for d in deltas.prefix(period) { guard let sum = checkedAdd(ticks, d) else { return nil }; ticks = sum }
            if let c = Cadence(numerator: ticks, denominator: Int64(period)), c.denominator == Int64(period), c.wholeTicks >= 2 { return c }
        }
        return nil
    }
    static func greatestCommonDivisor(_ a: Int64, _ b: Int64) -> Int64 {
        var x = abs(a), y = abs(b); while y != 0 { (x, y) = (y, x % y) }; return x
    }

    struct Rewriter {
        let plan: Plan
        private(set) var sequenceAnchorDTS: Int64? = nil, sequenceBaseOrdinal: Int64? = nil
        private var awaitingReanchor = true, landingLeadingPictures: Int64 = 0, decodeOrdinal: Int64 = 0, anchoredOnLanding = false
        private var sequenceLastDisplayIndex: Int64? = nil, landingEnvelopeAnchor: Int64? = nil, sequenceEnvelopeOrigin: Int64? = nil
        private(set) var unrepairedPictures = 0, repairedPictures = 0

        init(plan: Plan) { self.plan = plan }
        mutating func noteSeek() {
            awaitingReanchor = true; sequenceAnchorDTS = nil; sequenceBaseOrdinal = nil
            landingLeadingPictures = 0; decodeOrdinal = 0; anchoredOnLanding = false
            sequenceLastDisplayIndex = nil; landingEnvelopeAnchor = nil; sequenceEnvelopeOrigin = nil
        }
        mutating func noteLandingEnvelope(anchor: Int64?) { landingEnvelopeAnchor = plan.synthesizesDecodeLadder ? anchor : nil }
        mutating func noteLanding(leadingPictures: Int64) { landingLeadingPictures = max(0, leadingPictures) }

        mutating func rewrite(dts: Int64, pictureOrderCount: Int64, isKeyframe: Bool) -> (pts: Int64, dts: Int64)? {
            guard dts != Int64.min, plan.pocStep > 0 else { unrepairedPictures += 1; return nil }
            if isKeyframe, pictureOrderCount == 0 {
                sequenceAnchorDTS = awaitingReanchor ? dts : continuedSequenceAnchor(keyframeDTS: dts)
                sequenceBaseOrdinal = plan.presentationOrdinal(ladderTimestamp: dts)
                awaitingReanchor = false; decodeOrdinal = 0; anchoredOnLanding = false
                sequenceLastDisplayIndex = nil; sequenceEnvelopeOrigin = nil
            } else if awaitingReanchor, isKeyframe {
                guard pictureOrderCount % plan.pocStep == 0,
                      let anchorSlots = checkedSub(pictureOrderCount / plan.pocStep, landingLeadingPictures) else { unrepairedPictures += 1; return nil }
                let originSlots = plan.synthesizesDecodeLadder ? pictureOrderCount / plan.pocStep : anchorSlots
                guard let landingTicks = plan.synthesizesDecodeLadder ? plan.pictureOffset(originSlots) : checkedMul(originSlots, plan.step),
                      let anchor = checkedSub(dts, landingTicks) else { unrepairedPictures += 1; return nil }
                sequenceAnchorDTS = landingEnvelopeAnchor.map { max(min($0, anchor), anchor &- plan.keyframeAdvanceLimit) } ?? anchor
                landingEnvelopeAnchor = nil
                sequenceBaseOrdinal = plan.presentationOrdinal(ladderTimestamp: dts).flatMap { checkedSub($0, originSlots) }
                awaitingReanchor = false; decodeOrdinal = anchorSlots; anchoredOnLanding = true
                sequenceEnvelopeOrigin = nil; sequenceLastDisplayIndex = nil
            }
            guard let anchor = sequenceAnchorDTS, !awaitingReanchor else { unrepairedPictures += 1; return nil }
            let slot = decodeOrdinal; decodeOrdinal &+= 1
            guard pictureOrderCount >= 0 || (plan.synthesizesDecodeLadder && anchoredOnLanding),
                  pictureOrderCount % plan.pocStep == 0 else { unrepairedPictures += 1; return nil }
            let displayIndex = pictureOrderCount / plan.pocStep
            sequenceLastDisplayIndex = max(sequenceLastDisplayIndex ?? displayIndex, displayIndex)
            if plan.synthesizesDecodeLadder, !anchoredOnLanding, displayIndex >= 0,
               let off = plan.pictureOffset(displayIndex), let origin = checkedSub(dts, off) {
                sequenceEnvelopeOrigin = min(sequenceEnvelopeOrigin ?? origin, origin)
            }
            let pts = sequenceBaseOrdinal.flatMap { base -> Int64? in
                guard let ord = checkedAdd(base, displayIndex) else { return nil }
                return plan.presentationTimestamp(ordinal: ord)
            } ?? plan.pictureOffset(displayIndex).map { anchor &+ plan.shift &+ $0 }
              ?? (anchor &+ plan.shift &+ displayIndex &* plan.step)
            let newDTS = plan.synthesizesDecodeLadder
                ? (plan.pictureOffset(slot &- plan.decodeLeadPictures).map { anchor &+ plan.shift &+ $0 }
                    ?? (anchor &+ plan.shift &+ slot &* plan.step &- plan.decodeLead))
                : dts &+ plan.shift &- plan.decodeLead
            guard pts >= newDTS else { unrepairedPictures += 1; return nil }
            repairedPictures += 1; return (pts, newDTS)
        }

        private func continuedSequenceAnchor(keyframeDTS dts: Int64) -> Int64 {
            guard plan.synthesizesDecodeLadder, let prev = sequenceAnchorDTS, let last = sequenceLastDisplayIndex, last >= 0,
                  let pics = checkedAdd(last, 1), let len = plan.pictureOffset(pics),
                  let exp = checkedAdd(prev, len), let drift = checkedSub(dts, exp),
                  drift > pics / 2 + 1, drift <= plan.keyframeAdvanceLimit else { return dts }
            guard let origin = sequenceEnvelopeOrigin, let env = checkedAdd(origin, len) else { return exp }
            let slew = plan.step / 8
            return min(dts, max(dts &- plan.keyframeAdvanceLimit, exp &+ min(max(env &- exp, -slew), slew)))
        }
    }
}

/// Reads slice-header picture order counts via libavcodec's H.264/HEVC parser without decoding pixels.
final class H264PictureOrderReader {
    private var parser: UnsafeMutablePointer<AVCodecParserContext>? = nil
    private var context: UnsafeMutablePointer<AVCodecContext>? = nil
    private let codecID: AVCodecID
    var isFramePicture: Bool { parser?.pointee.picture_structure == AV_PICTURE_STRUCTURE_FRAME }
    var frameRate: AVRational? {
        guard let rate = context?.pointee.framerate, rate.num > 0, rate.den > 0 else { return nil }
        return rate
    }

    init?(codecParameters: UnsafePointer<AVCodecParameters>, timeBase: AVRational) {
        codecID = codecParameters.pointee.codec_id
        guard codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC,
              let codec = avcodec_find_decoder(codecID), let ctx = avcodec_alloc_context3(codec) else { return nil }
        self.context = ctx
        guard avcodec_parameters_to_context(ctx, codecParameters) >= 0 else { return nil }
        ctx.pointee.pkt_timebase = timeBase
        guard let parser = parserInit(codecID) else { return nil }
        self.parser = parser; parser.pointee.flags |= Int32(PARSER_FLAG_COMPLETE_FRAMES)
    }
    deinit { if let parser { av_parser_close(parser) }; var owned = context; avcodec_free_context(&owned) }

    static func openSession(containerFormatName: String?, allowedContainers: [Substring],
                            stream: UnsafeMutablePointer<AVStream>, allowHEVC: Bool) -> (reader: H264PictureOrderReader, videoDelay: Int, codecID: AVCodecID)? {
        let containers = containerFormatName?.split(separator: ",") ?? []
        guard allowedContainers.contains(where: { containers.contains($0) }), let par = stream.pointee.codecpar,
              par.pointee.codec_id == AV_CODEC_ID_H264 || (allowHEVC && par.pointee.codec_id == AV_CODEC_ID_HEVC),
              par.pointee.video_delay > 0,
              let reader = H264PictureOrderReader(codecParameters: par, timeBase: stream.pointee.time_base) else { return nil }
        return (reader, Int(par.pointee.video_delay), par.pointee.codec_id)
    }

    func reset() {
        guard let parser else { return }
        av_parser_close(parser); self.parser = parserInit(codecID)
        self.parser?.pointee.flags |= Int32(PARSER_FLAG_COMPLETE_FRAMES)
    }

    func pictureOrderCount(for packet: UnsafeMutablePointer<AVPacket>) -> Int64? {
        guard let parser, let context, let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        var outData: UnsafeMutablePointer<UInt8>? = nil, outSize: Int32 = 0
        let consumed = av_parser_parse2(parser, context, &outData, &outSize, data, packet.pointee.size,
                                        packet.pointee.pts, packet.pointee.dts, packet.pointee.pos)
        return consumed >= 0 && outSize > 0 ? Int64(parser.pointee.output_picture_number) : nil
    }
}

/// Per-demuxer ISO-BMFF H.264/HEVC timestamp repair session (#409, #513, #699).
final class H264CompositionOffsetRepairSession: H264TimestampRepairSession {
    enum Phase: Equatable { case sampling, repairing, off }
    private(set) var phase: Phase = .sampling
    private let streamIndex: Int32, videoDelay: Int, streamStartTime: Int64, ladderStart: Int64
    private let codecName: String, nominalStep: Int64?, timeBase: AVRational
    private var reader: H264PictureOrderReader? = nil, rewriter: H264CompositionOffsetRepair.Rewriter? = nil
    private let partialRepairCandidate: H264PartialCompositionRepairSession?
    private var monitorsPartialOffsets = false, sampledFramePictures = true
    private var samples: [H264CompositionOffsetRepair.Sample] = [], held = HeldPacketQueue<Int64?>()
    private var verdictDescription = "sampling"
    private var relanding = false, landingPictureOrder: Int64? = nil, landingTrailingCount: Int? = nil, landingVideoCount = 0

    init?(containerFormatName: String?, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32, ladderStart: Int64) {
        guard let opened = H264PictureOrderReader.openSession(
            containerFormatName: containerFormatName, allowedContainers: ["mov", "mp4"], stream: stream, allowHEVC: true
        ) else { return nil }
        self.streamIndex = streamIndex; self.videoDelay = opened.videoDelay
        self.streamStartTime = stream.pointee.start_time; self.ladderStart = ladderStart
        self.nominalStep = H264CompositionOffsetRepair.nominalFrameStep(frameRate: stream.pointee.avg_frame_rate, timeBase: stream.pointee.time_base)
        self.timeBase = stream.pointee.time_base; self.reader = opened.reader
        self.codecName = opened.codecID == AV_CODEC_ID_HEVC ? "HEVC" : "H.264"
        partialRepairCandidate = opened.codecID == AV_CODEC_ID_H264 && stream.pointee.start_time != Int64.min && ladderStart != Int64.min
            ? checkedSub(stream.pointee.start_time, ladderStart).flatMap {
                H264PartialCompositionRepairSession(stream: stream, streamIndex: streamIndex, presentationLead: $0)
            } : nil
    }
    deinit { held.freeAll() }

    var hasHeldPackets: Bool { !held.isEmpty }
    var isDecided: Bool { phase != .sampling }
    var decodeTimestampOffset: Int64? { phase == .repairing ? rewriter.map { $0.plan.shift - $0.plan.decodeLead } : nil }
    var keyframeAdvanceTicks: Int64 { phase == .repairing ? (rewriter?.plan.keyframeAdvanceLimit ?? 0) : 0 }

    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        switch phase {
        case .off: return monitorsPartialOffsets ? (partialRepairCandidate?.ingest(packet) ?? false) : false
        case .repairing:
            if relanding { return ingestAfterSeek(packet) }
            guard packet.pointee.stream_index == streamIndex else { return false }
            if var r = rewriter { applyRepair(to: packet, poc: reader?.pictureOrderCount(for: packet), using: &r); rewriter = r }
            return false
        case .sampling:
            var poc: Int64? = nil
            if packet.pointee.stream_index == streamIndex {
                poc = reader?.pictureOrderCount(for: packet)
                sampledFramePictures = sampledFramePictures && reader?.isFramePicture == true
                samples.append(.init(packet: packet, poc: poc))
            }
            held.append(packet, meta: poc)
            if (samples.count >= H264CompositionOffsetRepair.sampleTarget && !awaitsReordering)
                || held.bytes >= H264CompositionOffsetRepair.sampleByteBudget
                || held.count >= H264CompositionOffsetRepair.heldPacketCeiling || earlyHealthyVerdict { decide() }
            return true
        }
    }

    private func ingestAfterSeek(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        var poc: Int64? = nil
        if packet.pointee.stream_index == streamIndex {
            poc = reader?.pictureOrderCount(for: packet)
            if landingPictureOrder == nil {
                guard isKeyPacket(packet), let poc else {
                    if var r = rewriter { applyRepair(to: packet, poc: poc, using: &r); rewriter = r }
                    return false
                }
                landingPictureOrder = poc
            } else if landingTrailingCount == nil, let landing = landingPictureOrder, let poc, poc > landing { landingTrailingCount = held.count }
            landingVideoCount += 1
        } else if landingPictureOrder == nil { return false }
        held.append(packet, meta: poc)
        let wantsEnv = rewriter?.plan.synthesizesDecodeLadder == true && landingVideoCount < H264CompositionOffsetRepair.landingEnvelopePictures
        if (landingTrailingCount != nil && !wantsEnv)
            || held.bytes >= H264CompositionOffsetRepair.sampleByteBudget
            || held.count >= H264CompositionOffsetRepair.heldPacketCeiling { finishLanding() }
        return true
    }

    private func finishLanding() {
        relanding = false
        guard var rewriter else { return }
        if let landing = landingPictureOrder {
            var leading: Int64 = 0
            for i in held.liveIndices.prefix(landingTrailingCount ?? held.count) {
                if held[i].packet.pointee.stream_index == streamIndex, let poc = held[i].meta, poc < landing { leading += 1 }
            }
            rewriter.noteLanding(leadingPictures: leading)
            rewriter.noteLandingEnvelope(anchor: landingEnvelope(plan: rewriter.plan))
        }
        landingTrailingCount = nil; landingVideoCount = 0; landingPictureOrder = nil
        for i in held.liveIndices where held[i].packet.pointee.stream_index == streamIndex {
            applyRepair(to: held[i].packet, poc: held[i].meta, using: &rewriter)
        }
        self.rewriter = rewriter
    }

    private func landingEnvelope(plan: H264CompositionOffsetRepair.Plan) -> Int64? {
        guard plan.synthesizesDecodeLadder, plan.pocStep > 0 else { return nil }
        var earliest: Int64? = nil, first = true
        for i in held.liveIndices {
            let item = held[i]
            guard item.packet.pointee.stream_index == streamIndex, let poc = item.meta else { continue }
            if !first, isKeyPacket(item.packet), poc == 0 { break }
            first = false
            let dts = item.packet.pointee.dts
            guard dts != Int64.min, poc % plan.pocStep == 0,
                  let off = plan.pictureOffset(poc / plan.pocStep), let origin = checkedSub(dts, off) else { continue }
            earliest = min(earliest ?? origin, origin)
        }
        return earliest
    }

    private var awaitsReordering: Bool {
        guard samples.count < H264CompositionOffsetRepair.extendedSampleTarget,
              samples.allSatisfy({ $0.dts != Int64.min && $0.pts == $0.dts && $0.pictureOrderCount >= 0 }) else { return false }
        guard let reg = samples.indices.dropFirst().first(where: { samples[$0].pictureOrderCount < samples[$0 - 1].pictureOrderCount }) else { return true }
        return reg >= H264CompositionOffsetRepair.sampleTarget && samples.count - reg < videoDelay + 2
    }
    private var earlyHealthyVerdict: Bool {
        guard let last = samples.last else { return false }
        return last.pts != Int64.min && last.dts != Int64.min && last.pts != last.dts
    }

    func endOfStream() {
        if phase == .sampling { decide() }
        if relanding { finishLanding() }
        if monitorsPartialOffsets { partialRepairCandidate?.endOfStream() }
    }
    func noteSeek() {
        held.freeAll(); partialRepairCandidate?.noteSeek()
        switch phase {
        case .sampling: samples.removeAll(keepingCapacity: true); sampledFramePictures = true
        case .repairing:
            rewriter?.noteSeek(); reader?.reset()
            relanding = true; landingPictureOrder = nil; landingTrailingCount = nil; landingVideoCount = 0
        case .off: break
        }
    }
    func enqueueFront(_ packet: UnsafeMutablePointer<AVPacket>) { held.prepend(packet, meta: nil) }
    func dequeue() -> UnsafeMutablePointer<AVPacket>? {
        guard phase != .sampling, !relanding else { return nil }
        return held.popFirst()?.packet ?? (monitorsPartialOffsets ? partialRepairCandidate?.dequeue() : nil)
    }
    var summary: String {
        if monitorsPartialOffsets, let p = partialRepairCandidate, p.hasDecision { return p.summary }
        let c = rewriter.map { " repaired=\($0.repairedPictures) unrepaired=\($0.unrepairedPictures)" } ?? ""
        return "phase=\(phase) verdict=\(verdictDescription)\(c)"
    }

    private func decide(using nominalStep: Int64? = nil) {
        let rate = nominalStep.flatMap { H264CompositionOffsetRepair.rateCadence(bitstreamRate: reader?.frameRate, estimate: $0, timeBase: timeBase) }
        switch H264CompositionOffsetRepair.classify(samples: samples, videoDelay: videoDelay, streamStartTime: streamStartTime,
                                                    ladderStart: ladderStart, nominalStep: rate?.timestamp(at: 1) ?? nominalStep, rateCadence: rate) {
        case .repair(let plan):
            let cad = plan.cadence.map { " cadence=\($0.numerator)/\($0.denominator) phase=\(plan.ladderPhase) ladderAhead=\(plan.ladderOrdinalOffset)" } ?? ""
            verdictDescription = "repair step=\(plan.step) lead=\(plan.decodeLead) shift=\(plan.shift) pocStep=\(plan.pocStep)\(cad)\(plan.synthesizesDecodeLadder ? " ladder=nominal-rate" : "")"
            phase = .repairing
            var rewriter = H264CompositionOffsetRepair.Rewriter(plan: plan)
            for i in held.liveIndices where held[i].packet.pointee.stream_index == streamIndex {
                applyRepair(to: held[i].packet, poc: held[i].meta, using: &rewriter)
            }
            self.rewriter = rewriter
            EngineLog.emitLazy("[Demuxer] #409 missing \(codecName) composition offsets confirmed on stream \(streamIndex): \(verdictDescription) samples=\(samples.count)", category: .demux)
        case .healthy:
            if let first = samples.first, first.isKeyframe, first.pictureOrderCount == 0,
               first.dts == ladderStart, first.pts == streamStartTime { monitorsPartialOffsets = partialRepairCandidate != nil }
            verdictDescription = "healthy"; phase = .off; reader = nil
        case .inconclusive(let reason):
            if reason == "decode ladder is not uniform", nominalStep == nil, sampledFramePictures, let candidate = partialRepairCandidate,
               let fwd = H264PartialCompositionRepair.missingHeadForwardDepth(dts: samples.map(\.dts), pts: samples.map(\.pts), pocs: samples.map(\.pictureOrderCount), keys: samples.map(\.isKeyframe), streamStart: streamStartTime, ladderStart: ladderStart, reorderDepth: videoDelay),
               let firstPkt = held.liveIndices.first(where: { held[$0].packet.pointee.stream_index == streamIndex }).map({ held[$0].packet }),
               candidate.enableMissingHead(forwardDepth: fwd, firstPacket: firstPkt) {
                monitorsPartialOffsets = true; phase = .off; reader = nil
                for entry in held.detachAll() where !candidate.ingest(entry.packet) { held.append(entry.packet, meta: entry.meta) }
                samples.removeAll(keepingCapacity: false); return
            }
            if reason == "decode ladder is not uniform", nominalStep == nil, let step = self.nominalStep { decide(using: step); return }
            verdictDescription = "inconclusive (\(reason))"
            EngineLog.emitLazy("[Demuxer] #409 composition-offset probe on stream \(streamIndex) left the stream untouched: \(reason) (samples=\(samples.count))", category: .demux)
            phase = .off; reader = nil
        }
        samples.removeAll(keepingCapacity: false)
    }
    private func applyRepair(to packet: UnsafeMutablePointer<AVPacket>, poc: Int64?, using rewriter: inout H264CompositionOffsetRepair.Rewriter) {
        guard let poc, let r = rewriter.rewrite(dts: packet.pointee.dts, pictureOrderCount: poc, isKeyframe: isKeyPacket(packet)) else { return }
        packet.pointee.pts = r.pts; packet.pointee.dts = r.dts
    }
}

/// Repairs Matroska H.264 coding-order slots (#511) and forward-clamped CFR B-picture timestamps.
enum H264MatroskaSlotPermutation {
    typealias Sample = H264CompositionOffsetRepair.Sample
    static let sampleTarget = H264CompositionOffsetRepair.sampleTarget, minimumSamples = H264CompositionOffsetRepair.minimumSamples
    static let sampleByteBudget = H264CompositionOffsetRepair.sampleByteBudget, heldPacketCeiling = H264CompositionOffsetRepair.heldPacketCeiling
    static let lookaheadCeiling: Int64 = 32
    enum Verdict: Equatable, Sendable { case healthy, inconclusive(String), permute(pocStep: Int64), reconstruct(step: Int64, pocStep: Int64) }

    private static func timestamp(anchor: Int64, index: Int64, step: Int64) -> Int64? { checkedMul(index, step).flatMap { checkedAdd(anchor, $0) } }

    static func classify(samples: [Sample], videoDelay: Int, nominalStep: Int64? = nil) -> Verdict {
        guard videoDelay > 0, videoDelay <= 16 else { return .inconclusive("reorder delay \(videoDelay) outside 1...16") }
        let slots = samples.map(\.pts), stepsBack = zip(slots, slots.dropFirst()).contains(where: { $1 < $0 })
        if nominalStep == nil, stepsBack { return .healthy }
        guard samples.count >= minimumSamples else { return .inconclusive("only \(samples.count) sampled pictures") }
        guard slots.allSatisfy({ $0 != Int64.min }) else { return .inconclusive("presentation slots are not all stated") }
        guard let first = samples.first, first.isKeyframe, first.pictureOrderCount == 0 else { return .inconclusive("sample does not start on a picture-order origin") }
        let pocStep: Int64, ranks: [Int64]
        switch H264CompositionOffsetRepair.validatePOCWindow(samples: samples, videoDelay: videoDelay, allowContiguousPrefix: false, rankWord: "rank") {
        case .invalid(let reason): return .inconclusive(reason)
        case .valid(let step, let r): pocStep = step; ranks = r
        }
        if let step = nominalStep, step > 0, canReconstructClampedCFR(samples: samples, slots: slots, ranks: ranks, anchor: first.pts, step: step, videoDelay: videoDelay) {
            return .reconstruct(step: step, pocStep: pocStep)
        }
        if stepsBack { return .healthy }
        guard !zip(slots, slots.dropFirst()).contains(where: { $1 == $0 }) else { return .inconclusive("two pictures share a presentation slot") }
        for (i, rank) in ranks.enumerated() where Int64(i) - rank > Int64(videoDelay) {
            return .inconclusive("picture \(i) is \(Int64(i) - rank) slots behind its own, past a reorder delay of \(videoDelay)")
        }
        return .permute(pocStep: pocStep)
    }

    private static func canReconstructClampedCFR(samples: [Sample], slots: [Int64], ranks: [Int64], anchor: Int64, step: Int64, videoDelay: Int) -> Bool {
        var clamped = 0
        for (i, s) in samples.enumerated() {
            guard let expPTS = timestamp(anchor: anchor, index: ranks[i], step: step),
                  let expDTS = timestamp(anchor: anchor, index: Int64(i) - Int64(videoDelay), step: step), expPTS >= expDTS else { return false }
            if s.pts != expPTS {
                guard checkedSub(s.pts, expPTS) == step, s.pts == s.dts, !slots.contains(expPTS), slots.filter({ $0 == s.pts }).count == 2 else { return false }
                clamped += 1
            }
            if s.dts == Int64.min { guard i < videoDelay else { return false } }
            else if s.dts != expDTS { guard checkedSub(s.dts, expDTS) == step, s.pts != expPTS, s.dts == s.pts else { return false } }
        }
        return clamped >= 2
    }

    struct CFRRewriter {
        let step: Int64, pocStep: Int64, videoDelay: Int
        private(set) var brokenReason: String? = nil
        private var anchorPTS: Int64? = nil, decodeIndex: Int64 = 0
        init(step: Int64, pocStep: Int64, videoDelay: Int) { self.step = step; self.pocStep = pocStep; self.videoDelay = videoDelay }
        mutating func noteSeek() { anchorPTS = nil; decodeIndex = 0; brokenReason = nil }

        mutating func rewrite(pts: Int64, dts: Int64, pictureOrderCount: Int64?, isKeyframe: Bool) -> (pts: Int64, dts: Int64)? {
            guard brokenReason == nil else { return nil }
            if isKeyframe, pictureOrderCount == 0 { anchorPTS = pts != Int64.min ? pts : nil; decodeIndex = 0 }
            guard let anchorPTS else { return nil }
            defer { decodeIndex += 1 }
            guard let poc = pictureOrderCount, poc >= 0, pocStep > 0, poc % pocStep == 0 else { brokenReason = "a picture carries no usable picture order"; return nil }
            guard let expPTS = H264MatroskaSlotPermutation.timestamp(anchor: anchorPTS, index: poc / pocStep, step: step),
                  let expDTS = H264MatroskaSlotPermutation.timestamp(anchor: anchorPTS, index: decodeIndex - Int64(videoDelay), step: step) else {
                brokenReason = "timestamp reconstruction overflowed"; return nil
            }
            guard expPTS >= expDTS else { brokenReason = "reconstructed pts=\(expPTS) precedes dts=\(expDTS)"; return nil }
            guard (pts == expPTS || checkedSub(pts, expPTS) == step), (dts == expDTS || dts == Int64.min || checkedSub(dts, expDTS) == step) else {
                brokenReason = "the timestamp ladder changed shape (pts=\(pts)/\(expPTS) dts=\(dts)/\(expDTS))"; return nil
            }
            return (expPTS, expDTS)
        }
    }

    struct Sequence {
        let pocStep: Int64, videoDelay: Int
        private(set) var slots: [Int64] = []
        private var claimed: Set<Int64> = []
        private(set) var repairedPictures = 0, unrepairedPictures = 0, awaitingSequenceStart = true, brokenReason: String? = nil
        init(pocStep: Int64, videoDelay: Int) { self.pocStep = pocStep; self.videoDelay = videoDelay }
        mutating func noteSeek() { slots.removeAll(keepingCapacity: true); claimed.removeAll(keepingCapacity: true); awaitingSequenceStart = true }
        func unclaimedSlots() -> [Int64] { slots.indices.compactMap { claimed.contains(Int64($0)) ? nil : slots[$0] } }
        func slot(forRank rank: Int64) -> Int64? { rank >= 0 && rank < Int64(slots.count) ? slots[Int(rank)] : nil }

        mutating func admit(slot: Int64, pictureOrderCount: Int64?, isKeyframe: Bool) -> Int64? {
            guard brokenReason == nil else { return nil }
            if isKeyframe, pictureOrderCount == nil { brokenReason = "a keyframe carries no readable picture order"; return nil }
            if isKeyframe, pictureOrderCount == 0 { slots = [slot]; claimed = [0]; awaitingSequenceStart = false; repairedPictures += 1; return 0 }
            guard !awaitingSequenceStart, let last = slots.last else { unrepairedPictures += 1; return nil }
            guard slot > last else { brokenReason = "the slot ladder stopped rising"; return nil }
            slots.append(slot)
            let codingIndex = Int64(slots.count - 1)
            guard let poc = pictureOrderCount, poc >= 0, poc % pocStep == 0 else { unrepairedPictures += 1; claimed.insert(codingIndex); return nil }
            let rank = poc / pocStep
            guard codingIndex - rank <= Int64(videoDelay), rank - codingIndex <= H264MatroskaSlotPermutation.lookaheadCeiling else {
                unrepairedPictures += 1; claimed.insert(codingIndex); return nil
            }
            repairedPictures += 1; claimed.insert(rank); return rank
        }
    }
}

/// Per-demuxer Matroska H.264 slot permutation and clamped-CFR repair session (#511).
final class H264MatroskaSlotPermutationSession: H264TimestampRepairSession {
    enum Phase: Equatable { case sampling, permuting, reconstructing, off }
    private struct Meta { let isPicture: Bool; let pictureOrderCount: Int64?; var rank: Int64? }
    private(set) var phase: Phase = .sampling
    private let streamIndex: Int32, videoDelay: Int, reader: H264PictureOrderReader, nominalStep: Int64?
    private var samples: [H264CompositionOffsetRepair.Sample] = []
    private var pending = HeldPacketQueue<Meta>(), ready = HeldPacketQueue<Void>()
    private var sequence: H264MatroskaSlotPermutation.Sequence? = nil, cfrRewriter: H264MatroskaSlotPermutation.CFRRewriter? = nil
    private var verdictDescription = "sampling"

    init?(containerFormatName: String?, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32) {
        guard let opened = H264PictureOrderReader.openSession(
            containerFormatName: containerFormatName, allowedContainers: ["matroska"], stream: stream, allowHEVC: false
        ) else { return nil }
        self.streamIndex = streamIndex; self.videoDelay = opened.videoDelay; self.reader = opened.reader
        let rate = stream.pointee.avg_frame_rate.num > 0 && stream.pointee.avg_frame_rate.den > 0 ? stream.pointee.avg_frame_rate : stream.pointee.r_frame_rate
        let num = Int64(stream.pointee.time_base.den) * Int64(rate.den), den = Int64(stream.pointee.time_base.num) * Int64(rate.num)
        nominalStep = den > 0 && num > 0 && num % den == 0 ? num / den : nil
    }
    deinit { pending.freeAll(); ready.freeAll() }

    var isDecided: Bool { phase != .sampling }
    var decodeTimestampOffset: Int64? { nil }
    var keyframeAdvanceTicks: Int64 { 0 }

    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard phase != .off else { return false }
        let isPic = packet.pointee.stream_index == streamIndex, poc = isPic ? reader.pictureOrderCount(for: packet) : nil
        switch phase {
        case .sampling:
            if isPic { samples.append(.init(packet: packet, poc: poc)) }
            pending.append(packet, meta: Meta(isPicture: isPic, pictureOrderCount: poc, rank: nil))
            if samples.count >= H264MatroskaSlotPermutation.sampleTarget || pending.bytes >= H264MatroskaSlotPermutation.sampleByteBudget
                || pending.count >= H264MatroskaSlotPermutation.heldPacketCeiling || (nominalStep == nil && earlyHealthyVerdict) { decide() }
            return true
        case .reconstructing:
            if isPic, var rewriter = cfrRewriter {
                applyCFRRepair(to: packet, poc: poc, using: &rewriter); cfrRewriter = rewriter
                if let reason = rewriter.brokenReason {
                    verdictDescription = "stopped (\(reason))"; phase = .off; cfrRewriter = nil
                    EngineLog.emitLazy("[Demuxer] Matroska H.264 CFR reconstruction stopped on stream \(streamIndex): \(reason)", category: .demux)
                }
            }
            return false
        case .permuting:
            pending.append(packet, meta: Meta(isPicture: isPic, pictureOrderCount: poc, rank: isPic ? admit(packet, poc) : nil))
            drain(); return true
        case .off: return false
        }
    }

    private func admit(_ packet: UnsafeMutablePointer<AVPacket>, _ poc: Int64?) -> Int64? {
        let validPOC = packet.pointee.pts == Int64.min ? nil : poc, key = isKeyPacket(packet)
        if key, validPOC == 0 { settleRanksOfClosingSequence() }
        return sequence?.admit(slot: packet.pointee.pts, pictureOrderCount: validPOC, isKeyframe: key)
    }
    private func settleRanksOfClosingSequence() {
        guard let sequence, sequence.brokenReason == nil else { return }
        var waiting: [(index: Int, rank: Int64)] = []
        for i in pending.liveIndices {
            guard let rank = pending[i].meta.rank else { continue }
            if let slot = sequence.slot(forRank: rank) { pending[i].packet.pointee.pts = slot } else { waiting.append((i, rank)) }
            pending[i].meta.rank = nil
        }
        guard !waiting.isEmpty else { return }
        var free = sequence.unclaimedSlots()[...]
        for entry in waiting.sorted(by: { $0.rank < $1.rank }) {
            guard let slot = free.popFirst() else { break }
            pending[entry.index].packet.pointee.pts = slot
        }
    }
    private func drain() {
        while let entry = pending.first {
            if let rank = entry.meta.rank { guard let slot = sequence?.slot(forRank: rank) else { break }; entry.packet.pointee.pts = slot }
            _ = pending.popFirst(); ready.append(entry.packet, meta: ())
        }
        if sequence?.brokenReason != nil || pending.count >= H264MatroskaSlotPermutation.heldPacketCeiling || pending.bytes >= H264MatroskaSlotPermutation.sampleByteBudget {
            let reason = sequence?.brokenReason ?? "the lookahead outgrew its ceiling"
            EngineLog.emitLazy("[Demuxer] #511 Matroska slot permutation stopped on stream \(streamIndex): \(reason) (repaired=\(sequence?.repairedPictures ?? 0))", category: .demux)
            verdictDescription = "stopped (\(reason))"; pending.drainPackets(into: &ready); phase = .off; sequence = nil
        }
    }
    private var earlyHealthyVerdict: Bool {
        guard samples.count >= 2 else { return false }
        let last = samples[samples.count - 1], prev = samples[samples.count - 2]
        return last.pts != Int64.min && prev.pts != Int64.min && last.pts < prev.pts
    }
    private func decide() {
        switch H264MatroskaSlotPermutation.classify(samples: samples, videoDelay: videoDelay, nominalStep: nominalStep) {
        case .permute(let pocStep):
            verdictDescription = "permute pocStep=\(pocStep)"; phase = .permuting; sequence = .init(pocStep: pocStep, videoDelay: videoDelay)
            EngineLog.emitLazy("[Demuxer] #511 Matroska H.264 slots in coding order confirmed on stream \(streamIndex): \(verdictDescription) samples=\(samples.count) slots=\(samples.first?.pts ?? 0)...\(samples.last?.pts ?? 0)", category: .demux)
            for i in pending.liveIndices where pending[i].meta.isPicture { pending[i].meta.rank = admit(pending[i].packet, pending[i].meta.pictureOrderCount) }
            drain()
        case .reconstruct(let step, let pocStep):
            verdictDescription = "reconstruct step=\(step) pocStep=\(pocStep)"; phase = .reconstructing
            var rewriter = H264MatroskaSlotPermutation.CFRRewriter(step: step, pocStep: pocStep, videoDelay: videoDelay)
            for i in pending.liveIndices where pending[i].meta.isPicture { applyCFRRepair(to: pending[i].packet, poc: pending[i].meta.pictureOrderCount, using: &rewriter) }
            cfrRewriter = rewriter; pending.drainPackets(into: &ready)
            EngineLog.emitLazy("[Demuxer] Matroska H.264 clamped CFR timestamps confirmed on stream \(streamIndex): \(verdictDescription) samples=\(samples.count)", category: .demux)
        case .healthy:
            verdictDescription = "healthy"; phase = .off; pending.drainPackets(into: &ready); sequence = nil
        case .inconclusive(let reason):
            verdictDescription = "inconclusive (\(reason))"
            EngineLog.emitLazy("[Demuxer] #511 Matroska slot probe on stream \(streamIndex) left the stream untouched: \(reason) (samples=\(samples.count))", category: .demux)
            phase = .off; pending.drainPackets(into: &ready); sequence = nil
        }
        samples.removeAll(keepingCapacity: false)
    }

    func endOfStream() { if phase == .sampling { decide() }; pending.drainPackets(into: &ready) }
    func noteSeek() {
        pending.freeAll(); ready.freeAll(); reader.reset()
        if phase == .sampling { samples.removeAll(keepingCapacity: true) }
        sequence?.noteSeek(); cfrRewriter?.noteSeek()
    }
    func enqueueFront(_ packet: UnsafeMutablePointer<AVPacket>) { ready.prepend(packet, meta: ()) }
    func dequeue() -> UnsafeMutablePointer<AVPacket>? { ready.popFirst()?.packet }
    var summary: String { "phase=\(phase) verdict=\(verdictDescription) repaired=\(sequence?.repairedPictures ?? 0) unrepaired=\(sequence?.unrepairedPictures ?? 0)" }

    private func applyCFRRepair(to packet: UnsafeMutablePointer<AVPacket>, poc: Int64?, using rewriter: inout H264MatroskaSlotPermutation.CFRRewriter) {
        if let r = rewriter.rewrite(pts: packet.pointee.pts, dts: packet.pointee.dts, pictureOrderCount: poc, isKeyframe: isKeyPacket(packet)) {
            packet.pointee.pts = r.pts; packet.pointee.dts = r.dts
        }
    }
}
