// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreMedia
import CoreVideo
import os

struct SendableBuffer: @unchecked Sendable { let value: CVPixelBuffer }
struct DeliveredFrame: Sendable { let buffer: SendableBuffer, pts: CMTime, hdr10Data: Data?, dmNAL: [UInt8]? }

/// Ordered, single-owner delivery of decoded and composed frames on one serial `.userInteractive` queue.
final class OrderedDelivery: @unchecked Sendable {
    private static let signpostLog = OSLog(subsystem: EngineLog.subsystem, category: "dovi.delivery")
    private struct PendingEntry { let frame: DeliveredFrame?, signpostID: OSSignpostID }
    private struct PendingCounts: Sendable { var current = 0, peak = 0 }

    private let queue: DispatchQueue, stallThreshold: Int
    private let pendingCounts = OSAllocatedUnfairLock(initialState: PendingCounts())

    // Confined to `queue`.
    private var epoch: UInt64 = 0, nextToEmit: UInt64 = 0, pending: [UInt64: PendingEntry] = [:]
    private var onFrame: DecodedFrameHandler?, stallLogPending = false, stallSkippedTickets: UInt64 = 0

    init(maxFramesInFlight: Int, maxLayerSkew: Int, label: String = "de.superuser404.dovi.delivery") {
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        self.stallThreshold = maxFramesInFlight + maxLayerSkew + 2
    }

    func setOnFrame(_ handler: DecodedFrameHandler?) { queue.async { [self] in onFrame = handler } }
    func fulfil(ticket: UInt64, epoch callerEpoch: UInt64, _ frame: DeliveredFrame) { enqueue(ticket: ticket, epoch: callerEpoch, frame: frame, skipped: false) }
    func skip(ticket: UInt64, epoch callerEpoch: UInt64) { enqueue(ticket: ticket, epoch: callerEpoch, frame: nil, skipped: true) }

    private func enqueue(ticket: UInt64, epoch callerEpoch: UInt64, frame: DeliveredFrame?, skipped: Bool) {
        let id = OSSignpostID(log: Self.signpostLog)
        if skipped { os_signpost(.begin, log: Self.signpostLog, name: "Delivery", signpostID: id, "ticket=%{public}llu skipped", ticket) }
        else { os_signpost(.begin, log: Self.signpostLog, name: "Delivery", signpostID: id, "ticket=%{public}llu", ticket) }
        queue.async { [self] in
            guard callerEpoch == epoch, ticket >= nextToEmit else {
                os_signpost(.end, log: Self.signpostLog, name: "Delivery", signpostID: id, "dropped"); return
            }
            pending[ticket] = PendingEntry(frame: frame, signpostID: id)
            updatePendingCounts(); drainReady()
        }
    }

    func resetAsync(epoch newEpoch: UInt64, nextTicket: UInt64) {
        queue.async { [self] in
            for e in pending.values { os_signpost(.end, log: Self.signpostLog, name: "Delivery", signpostID: e.signpostID, "reset") }
            epoch = newEpoch; nextToEmit = nextTicket; pending.removeAll(); stallLogPending = false
            pendingCounts.withLock { $0 = PendingCounts() }
        }
    }

    func barrier() { dispatchPrecondition(condition: .notOnQueue(queue)); queue.sync {} }
    func reset(epoch newEpoch: UInt64, nextTicket: UInt64) { resetAsync(epoch: newEpoch, nextTicket: nextTicket); barrier() }

    private func drainReady() {
        defer { updatePendingCounts() }
        while true {
            if let entry = pending.removeValue(forKey: nextToEmit) {
                nextToEmit &+= 1; stallLogPending = false
                if let frame = entry.frame { emit(frame) }
                os_signpost(.end, log: Self.signpostLog, name: "Delivery", signpostID: entry.signpostID)
                continue
            }
            guard pending.count > stallThreshold else { break }
            if !stallLogPending {
                EngineLog.emitLazy("[OrderedDelivery] stall guard: ticket \(nextToEmit) never arrived with \(pending.count) frames pending; skipping", category: .swPlayback)
                stallLogPending = true
            }
            guard let oldest = pending.keys.min(), oldest > nextToEmit else {
                nextToEmit &+= 1; stallSkippedTickets &+= 1; continue
            }
            stallSkippedTickets &+= oldest &- nextToEmit; nextToEmit = oldest
        }
    }

    private func emit(_ frame: DeliveredFrame) {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
        DoviDisplayMetadata.attach(rpuNAL: frame.dmNAL, to: frame.buffer.value)
        if DoviDmPassthroughProbe.shared.isOn {
            DoviDmPassthroughProbe.shared.observe(buffer: frame.buffer.value, key: DualLayerVideoDecoder.canonicalKey(pts: frame.pts), pts: frame.pts)
        }
        onFrame?(frame.buffer.value, frame.pts, frame.hdr10Data)
    }

    private func updatePendingCounts() {
        let count = pending.count
        pendingCounts.withLock { $0.current = count; if count > $0.peak { $0.peak = count } }
    }

    func takePeakPendingCount() -> Int { pendingCounts.withLock { let p = $0.peak; $0.peak = $0.current; return p } }
    var currentPendingCount: Int { pendingCounts.withLock { $0.current } }
    var pendingCountForTesting: Int { queue.sync { pending.count } }
    var nextToEmitForTesting: UInt64 { queue.sync { nextToEmit } }
    var stallSkippedTicketsForTesting: UInt64 { queue.sync { stallSkippedTickets } }
    var hasOnFrameForTesting: Bool { queue.sync { onFrame != nil } }
    var currentOnFrame: DecodedFrameHandler? { queue.sync { onFrame } }
}

/// Fixed-capacity ring buffer for per-frame Dolby Vision metadata keyed by 90 kHz canonical PTS.
struct FrameSideDataRing: Sendable {
    static let capacity = 32
    static let jitterToleranceTicks: Int64 = 300

    static func distance(_ a: Int64, _ b: Int64) -> UInt64? {
        guard a != Int64.min, b != Int64.min else { return nil }
        let (d, o) = a.subtractingReportingOverflow(b); return o ? nil : d.magnitude
    }

    static func isWithinJitter(_ a: Int64, _ b: Int64) -> Bool { distance(a, b).map { $0 <= UInt64(jitterToleranceTicks) } ?? false }

    struct DisplayMetadataPayload: Sendable {
        var composed: [UInt8]? = nil, baseLayer: [UInt8]? = nil, rawRPU: [UInt8]? = nil, rawRPUIsFEL = false
    }

    struct Entry: Sendable {
        var key: Int64, params: DoviMetalParams?, dmNAL: [UInt8]?, baseLayerNAL: [UInt8]?, rawRPU: [UInt8]?, rawRPUIsFEL: Bool
        init(key: Int64, params: DoviMetalParams? = nil, dmNAL: [UInt8]? = nil,
             baseLayerNAL: [UInt8]? = nil, rawRPU: [UInt8]? = nil, rawRPUIsFEL: Bool = false) {
            self.key = key; self.params = params; self.dmNAL = dmNAL
            self.baseLayerNAL = baseLayerNAL; self.rawRPU = rawRPU; self.rawRPUIsFEL = rawRPUIsFEL
        }
    }

    private var buffer: [Entry?] = Array(repeating: nil, count: FrameSideDataRing.capacity)
    private var writeIndex = 0, entryCount = 0

    var count: Int { entryCount }
    var isEmpty: Bool { entryCount == 0 }
    var paramsCount: Int { countMatching { $0.params != nil } }
    var dmNALCount: Int { countMatching { $0.dmNAL != nil } }

    private func slotIndex(_ offset: Int) -> Int { (writeIndex - entryCount + offset + Self.capacity) % Self.capacity }

    private func countMatching(_ p: (Entry) -> Bool) -> Int {
        var n = 0; for i in 0..<entryCount where buffer[slotIndex(i)].map(p) == true { n += 1 }; return n
    }

    private func findNearestIndex(key: Int64, where predicate: (Entry) -> Bool) -> Int? {
        var best: Int?, minDiff = UInt64.max
        for i in 0..<entryCount {
            let idx = slotIndex(i)
            guard let e = buffer[idx], predicate(e), let diff = Self.distance(e.key, key),
                  diff <= UInt64(Self.jitterToleranceTicks), diff < minDiff else { continue }
            minDiff = diff; best = idx; if diff == 0 { break }
        }
        return best
    }

    mutating func insert(key: Int64, params: DoviMetalParams? = nil, dmNAL: [UInt8]? = nil,
                         baseLayerNAL: [UInt8]? = nil, rawRPU: [UInt8]? = nil, rawRPUIsFEL: Bool = false) {
        for i in 0..<entryCount {
            let idx = slotIndex(i)
            if let e = buffer[idx], e.key == key {
                if let params { buffer[idx]?.params = params }
                if let dmNAL { buffer[idx]?.dmNAL = dmNAL }
                if let baseLayerNAL { buffer[idx]?.baseLayerNAL = baseLayerNAL }
                if let rawRPU { buffer[idx]?.rawRPU = rawRPU; buffer[idx]?.rawRPUIsFEL = rawRPUIsFEL }
                return
            }
        }
        buffer[writeIndex] = Entry(key: key, params: params, dmNAL: dmNAL, baseLayerNAL: baseLayerNAL, rawRPU: rawRPU, rawRPUIsFEL: rawRPUIsFEL)
        writeIndex = (writeIndex + 1) % Self.capacity
        if entryCount < Self.capacity { entryCount += 1 }
    }

    func findNearestIndex(key: Int64) -> Int? { findNearestIndex(key: key) { _ in true } }
    func find(key: Int64) -> Entry? { findNearestIndex(key: key).flatMap { buffer[$0] } }
    mutating func removeDisplayMetadata(key: Int64) -> [UInt8]? { removeDisplayMetadataPayload(key: key).composed }
    mutating func removeDisplayMetadataForms(key: Int64) -> (composed: [UInt8]?, baseLayer: [UInt8]?) {
        let p = removeDisplayMetadataPayload(key: key); return (p.composed, p.baseLayer)
    }

    mutating func removeDisplayMetadataPayload(key: Int64) -> DisplayMetadataPayload {
        guard let idx = findNearestIndex(key: key, where: { $0.dmNAL != nil || $0.baseLayerNAL != nil || $0.rawRPU != nil }),
              let e = buffer[idx] else { return DisplayMetadataPayload() }
        buffer[idx]?.dmNAL = nil; buffer[idx]?.baseLayerNAL = nil; buffer[idx]?.rawRPU = nil
        return DisplayMetadataPayload(composed: e.dmNAL, baseLayer: e.baseLayerNAL, rawRPU: e.rawRPU, rawRPUIsFEL: e.rawRPUIsFEL)
    }

    mutating func removeParams(key: Int64) -> DoviMetalParams? {
        guard let idx = findNearestIndex(key: key, where: { $0.params != nil }), let p = buffer[idx]?.params else { return nil }
        buffer[idx]?.params = nil; return p
    }

    mutating func removeAll() { buffer = Array(repeating: nil, count: Self.capacity); writeIndex = 0; entryCount = 0 }
}

/// Restamps each enhancement-layer packet with the base-layer presentation time of its matching display slot.
struct DualLayerPictureAlignment {
    static let maxSlotDistance = 16
    var maxBackwardRestamp = DualLayerPictureAlignment.maxSlotDistance
    private(set) var unabsorbableRestamps = 0, reorderedUnits = 0, lastEnhancementPlaced = false

    private struct Layer {
        var counter = HEVCPictureOrderCount(), offset: Int?
        mutating func slot(_ p: HEVCPictureOrderCount.Picture, unit: Int) -> Int? {
            if p.startsSequence { offset = unit - p.poc; return unit }
            guard let offset else { return nil }
            let s = p.poc + offset
            if abs(s - unit) > DualLayerPictureAlignment.maxSlotDistance { self.offset = nil; return nil }
            return s
        }
    }

    private var base = Layer(), enhancement = Layer(), units = 0, baseTime: [Int: Int64] = [:]
    private var origin: (slot: Int, pts: Int64)?, latest: (slot: Int, pts: Int64)?, baseReordered = false

    mutating func seedBaseParameterSets(_ nals: [[UInt8]]) { base.counter.feedParameterSets(nals) }
    mutating func reset() {
        base.counter.reset(); base.offset = nil; enhancement.counter.reset(); enhancement.offset = nil
        units = 0; baseTime.removeAll(); origin = nil; latest = nil; baseReordered = false
    }

    mutating func enhancementPTS(_ data: UnsafePointer<UInt8>, _ size: Int, framing: VideoNALFraming, pts: Int64) -> Int64 {
        var bl: HEVCPictureOrderCount.Picture?, el: HEVCPictureOrderCount.Picture?
        A53SEIParser.forEachNAL(data, size, framing) { nal, len in
            let type = (nal[0] >> 1) & 0x3F
            if type == 63 { if len > 4, let p = enhancement.counter.feed(nal + 2, len - 2), el == nil { el = p } }
            else if type < 48 { if let p = base.counter.feed(nal, len), bl == nil { bl = p } }
        }
        let unit = units; units += 1; lastEnhancementPlaced = false
        let blSlot = bl.flatMap { base.slot($0, unit: unit) }
        var elSlot = el.flatMap { enhancement.slot($0, unit: unit) }
        if let slot = elSlot, (blSlot ?? unit) - slot > maxBackwardRestamp { unabsorbableRestamps += 1; elSlot = nil }
        guard pts != Int64.min else { return pts }
        if let blSlot {
            baseTime[blSlot] = pts
            if baseTime.count > 64 { for s in baseTime.keys where s < unit - 32 { baseTime.removeValue(forKey: s) } }
            if origin == nil { origin = (blSlot, pts) }
            if let latest, blSlot < latest.slot { baseReordered = true }
            latest = (blSlot, pts)
        }
        guard let elSlot else { return pts }
        lastEnhancementPlaced = true
        if elSlot == blSlot { return pts }
        if let known = baseTime[elSlot] { reorderedUnits += 1; return known }
        guard let origin, let latest, elSlot > latest.slot || baseReordered, latest.slot != origin.slot,
              let result = Self.extrapolate(origin: origin, latest: latest, slot: elSlot) else {
            lastEnhancementPlaced = false; return pts
        }
        reorderedUnits += 1; return result
    }

    static func extrapolate(origin: (slot: Int, pts: Int64), latest: (slot: Int, pts: Int64), slot: Int) -> Int64? {
        guard let span = checkedSub(latest.pts, origin.pts), let slotSpan = checkedSub(latest.slot, origin.slot),
              slotSpan != 0, let ahead = checkedSub(slot, latest.slot) else { return nil }
        let perSlot = Double(span) / Double(slotSpan)
        guard perSlot > 0, perSlot.isFinite else { return nil }
        let offset = (Double(ahead) * perSlot).rounded()
        guard offset.isFinite, offset > -9.223372036854775807e18, offset < 9.223372036854775807e18 else { return nil }
        return checkedAdd(latest.pts, Int64(offset))
    }

    private static func checkedSub<T: FixedWidthInteger>(_ a: T, _ b: T) -> T? { let (v, o) = a.subtractingReportingOverflow(b); return o ? nil : v }
    private static func checkedAdd<T: FixedWidthInteger>(_ a: T, _ b: T) -> T? { let (v, o) = a.addingReportingOverflow(b); return o ? nil : v }
}
#endif
