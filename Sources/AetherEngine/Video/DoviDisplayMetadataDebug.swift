// Only in DEBUG builds with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision && DEBUG
import Foundation
import Dovi
import os

/// On-device Dolby Vision consumption test: pins attached RPU to one captured frame's metadata on a fixed toggle period.
final class DoviPinTest: @unchecked Sendable {
    private let emit: @Sendable (String) -> Void
    init(emit: @escaping @Sendable (String) -> Void = { EngineLog.emitLazy($0, category: .engine) }) { self.emit = emit }

    static let minimumPeriod: TimeInterval = 0.1, thresholdScanLimit = 7200, maximumPeriod: TimeInterval = 3600

    enum Capture: Equatable, Sendable {
        case darkest(frames: Int), brightest(frames: Int), atMost(Field, UInt16), atLeast(Field, UInt16)
        enum Field: String, Equatable, Sendable { case avgPQ = "avgpq", maxPQ = "maxpq" }
    }
    struct Config: Equatable, Sendable { var capture: Capture; var period: TimeInterval = 2 }
    struct L1: Equatable, Sendable { let min: UInt16, max: UInt16, avg: UInt16 }

    private struct State: Sendable {
        let config: Config
        var scanned = 0, unparseableCount = 0, isDisarmed = false
        var best: [UInt8]? = nil, bestL1: L1? = nil, bestIndex = 0
        var pinned: [UInt8]? = nil, pinnedL1: L1? = nil, pinnedSourceIndex = 0
        var armedAt: CFAbsoluteTime = 0, lastPhaseWasPinned = false, pendingLogs: [String] = []
    }

    private let state = OSAllocatedUnfairLock<State?>(initialState: nil)

    func configure(_ config: Config?) {
        state.withLock { $0 = config.map { State(config: $0) } }
        emit(config.map { "dv-pin: armed \($0.capture), period \($0.period)s" } ?? "dv-pin: disarmed")
    }

    var isPinned: Bool { state.withLock { $0?.pinned != nil } }
    var isArmed: Bool { state.withLock { $0 != nil } }

    func substitute(_ nal: [UInt8]?) -> [UInt8]? {
        let (result, logs): ([UInt8]?, [String]) = state.withLock { st in
            var pending: [String] = []
            return (Self.substituteLocked(nal, state: &st, logs: &pending), pending)
        }
        logs.forEach(emit)
        return result
    }

    private static func substituteLocked(_ nal: [UInt8]?, state: inout State?, logs: inout [String]) -> [UInt8]? {
        guard var st = state else { return nal }
        if st.pinned == nil {
            if let nal { considerForCapture(nal, into: &st) }
            logs.append(contentsOf: st.pendingLogs); st.pendingLogs.removeAll()
            state = st.isDisarmed ? nil : st
            return nal
        }
        defer { state = st }
        guard let pinned = st.pinned, nal != nil else { return nal }
        let usePin: Bool
        if st.config.period <= 0 { usePin = true }
        else {
            let phases = (CFAbsoluteTimeGetCurrent() - st.armedAt) / max(st.config.period, minimumPeriod)
            usePin = phases.isFinite && Int(phases) % 2 == 1
        }
        if usePin != st.lastPhaseWasPinned {
            st.lastPhaseWasPinned = usePin
            let desc = st.pinnedL1.map { "frame \(st.pinnedSourceIndex), L1 max \($0.max) avg \($0.avg)" } ?? "frame \(st.pinnedSourceIndex)"
            logs.append("dv-pin: phase -> \(usePin ? "PINNED (\(desc))" : "LIVE")")
        }
        return usePin ? pinned : nal
    }

    private static func considerForCapture(_ nal: [UInt8], into st: inout State) {
        st.scanned += 1
        guard let l1 = parseL1(ofNAL: nal) else {
            st.unparseableCount += 1
            switch st.config.capture {
            case .darkest(let frames), .brightest(let frames): if st.scanned >= frames { commit(&st) }
            case .atMost, .atLeast:
                if (st.unparseableCount >= 300 && st.bestL1 == nil) || st.scanned >= thresholdScanLimit { commit(&st) }
            }
            return
        }
        func keep() { st.best = nal; st.bestL1 = l1; st.bestIndex = st.scanned - 1 }
        func field(_ f: Capture.Field) -> UInt16 { f == .avgPQ ? l1.avg : l1.max }
        switch st.config.capture {
        case .darkest(let frames):
            if st.bestL1 == nil || l1.avg < st.bestL1!.avg { keep() }
            if st.scanned >= frames { commit(&st) }
        case .brightest(let frames):
            if st.bestL1 == nil || l1.avg > st.bestL1!.avg { keep() }
            if st.scanned >= frames { commit(&st) }
        case .atMost(let f, let v):
            if field(f) <= v { keep(); commit(&st) } else if st.scanned >= thresholdScanLimit { commit(&st) }
        case .atLeast(let f, let v):
            if field(f) >= v { keep(); commit(&st) } else if st.scanned >= thresholdScanLimit { commit(&st) }
        }
    }

    private static func commit(_ st: inout State) {
        guard let best = st.best, let l1 = st.bestL1 else {
            let found = st.unparseableCount < st.scanned ? "no frame matching the rule" : "no parseable L1"
            st.pendingLogs.append("dv-pin: scan of \(st.scanned) frame(s) (\(st.unparseableCount) unparseable) found \(found); test not armed")
            st.isDisarmed = true; return
        }
        st.pinned = best; st.pinnedL1 = l1; st.pinnedSourceIndex = st.bestIndex; st.armedAt = CFAbsoluteTimeGetCurrent()
        st.pendingLogs.append(String(format: "dv-pin: captured frame %d after %d scanned, L1 min %d max %d avg %d (%.1f / %.1f nits max/avg), %d byte NAL; toggling every %.1fs",
                                     st.bestIndex, st.scanned, Int(l1.min), Int(l1.max), Int(l1.avg),
                                     DoviRpuSurvey.pqCodeToNits(l1.max), DoviRpuSurvey.pqCodeToNits(l1.avg), best.count, st.config.period))
    }

    private static func parseL1(ofNAL nal: [UInt8]) -> L1? {
        DoviStreamWalker.withParsedRpu(nal) { rpu in
            guard let dm = dovi_rpu_get_vdr_dm_data(rpu) else { return nil }
            defer { dovi_rpu_free_vdr_dm_data(dm) }
            return dm.pointee.dm_data.level1.map { L1(min: $0.pointee.min_pq, max: $0.pointee.max_pq, avg: $0.pointee.avg_pq) }
        }
    }

    static func parse(spec: String) -> Config? {
        var capture: Capture?, period: TimeInterval = 2
        func val(_ field: String, _ prefix: String) -> String? {
            field.lowercased().hasPrefix(prefix) ? String(field.dropFirst(prefix.count)) : nil
        }
        for raw in spec.split(separator: ",") {
            let f = raw.trimmingCharacters(in: .whitespaces)
            if let v = val(f, "darkest:"), let n = Int(v) { capture = .darkest(frames: max(1, n)) }
            else if let v = val(f, "brightest:"), let n = Int(v) { capture = .brightest(frames: max(1, n)) }
            else if let v = val(f, "maxpq<="), let n = UInt16(v) { capture = .atMost(.maxPQ, n) }
            else if let v = val(f, "maxpq>="), let n = UInt16(v) { capture = .atLeast(.maxPQ, n) }
            else if let v = val(f, "avgpq<="), let n = UInt16(v) { capture = .atMost(.avgPQ, n) }
            else if let v = val(f, "avgpq>="), let n = UInt16(v) { capture = .atLeast(.avgPQ, n) }
            else if let v = val(f, "period:"), let s = TimeInterval(v), s.isFinite {
                period = s <= 0 ? 0 : min(max(s, minimumPeriod), maximumPeriod)
            }
        }
        return capture.map { Config(capture: $0, period: period) }
    }
}

enum DoviDisplayMetadataDebug {
    static let shared = DoviPinTest()
    static func configure(_ config: DoviPinTest.Config?) { shared.configure(config) }
    static var isPinned: Bool { shared.isPinned }
    static var isArmed: Bool { shared.isArmed }
    static func substitute(_ nal: [UInt8]?) -> [UInt8]? { shared.substitute(nal) }
    static func parse(spec: String) -> DoviPinTest.Config? { DoviPinTest.parse(spec: spec) }
}

extension AetherEngine {
    @discardableResult
    @_spi(Diagnostics)
    public static func armDolbyVisionPinTest(_ spec: String?) -> Bool {
        guard let spec else { DoviDisplayMetadataDebug.configure(nil); return true }
        guard let config = DoviDisplayMetadataDebug.parse(spec: spec) else {
            EngineLog.emitLazy("dv-pin: could not parse '\(spec)', expected something like 'darkest:240,period:2' or 'avgpq<=1200,period:2'. Not armed.", category: .engine)
            return false
        }
        DoviDisplayMetadataDebug.configure(config)
        return true
    }

    @_spi(Diagnostics) public static var dolbyVisionPinIsActive: Bool { DoviDisplayMetadataDebug.isPinned }
    @_spi(Diagnostics) public static var dolbyVisionPinIsArmed: Bool { DoviDisplayMetadataDebug.isArmed }
}
#endif
