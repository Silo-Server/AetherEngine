import Foundation
import CoreMedia
import CoreVideo
import AVFoundation

#if canImport(UIKit)
import UIKit
#endif
#if os(tvOS)
import AVKit
import QuartzCore
#endif

/// HDMI dynamic-range and refresh-rate handshake via `AVDisplayManager` on tvOS; no-op stub on other platforms.
@MainActor
final class DisplayCriteriaController {

    /// Optional window discovery override for multi-window or custom-presentation hosts.
    nonisolated(unsafe) static var windowProvider: (@MainActor () -> Any?)?

    /// Process-wide proof that this display engages HDR (headroom > 1.0 or accepted HDR master).
    /// Never cleared by `reset()` or headroom 1.0 (HDR playback pulls `currentEDRHeadroom` back to 1.00);
    /// cleared only on backgrounding or master refusal via `forgetPanelProof`.
    private static var panelProvenToEngageHDRInProcess = false {
        didSet { if panelProvenToEngageHDRInProcess { observeProofInvalidation() } }
    }
    private(set) var panelProvenToEngageHDR: Bool {
        get { Self.panelProvenToEngageHDRInProcess }
        set { Self.panelProvenToEngageHDRInProcess = newValue }
    }

    #if os(iOS) || os(tvOS)
    private static var proofInvalidationObserver: NSObjectProtocol?
    private static func observeProofInvalidation() {
        guard proofInvalidationObserver == nil else { return }
        proofInvalidationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { forgetPanelProof("leaving for the background") } }
    }
    #else
    private static func observeProofInvalidation() {}
    #endif

    struct PreWriteRecord: Equatable {
        let armGeneration: Int; let relation: PanelRateRelation; let switchInFlight: Bool; let writtenAtNanos: UInt64
    }
    private var preWriteRelation: PreWriteRecord?
    var preWriteRecordForTesting: PreWriteRecord? {
        get { preWriteRelation }
        set { preWriteRelation = newValue }
    }
    private var preWriteCadenceToken = 0
    private var arrivedGeneration: Int?

    // MARK: - Pure decision types, constants & verdicts

    struct AppliedCriteria: Equatable {
        let isHDR: Bool; let effectiveRate: Float; let codecType: CMVideoCodecType; let hasExtensions: Bool
    }
    struct ObservedEndBudget: Equatable { let armGeneration: Int; let deadlineNanos: UInt64 }
    struct PanelCadenceRun: Equatable {
        let relation: PanelRateRelation; let startedAtMs: Int
        func heldMs(atMs: Int) -> Int { max(0, atMs - startedAtMs) }
    }
    struct PanelCadenceHistory: Equatable {
        var run: PanelCadenceRun?; var restarts = 0; var longestHeldMs = 0
        var logDescription: String {
            "the cadence run broke \(restarts) time\(restarts == 1 ? "" : "s"), "
            + "longest unbroken \(longestHeldMs)ms of the \(panelMultipleDwellMs)ms a multiple needs"
        }
    }

    enum ApplyResult { case willSwitch, applied, unchanged }
    enum SettleCap: Equatable { case standard, awaitObservedEnd }
    enum CriteriaAttribution: Equatable { case engineRateOnly, engineHDR, hostDriven }
    enum Stage1PollVerdict: Equatable { case settled, started(StartSignal), pollAgain, noSwitch }
    enum EndedSwitchFlagVerdict: Equatable { case followOnStart, flagCleared, panelArrived, graceSpent }

    /// Stage 1 blind-poll start grace (#274): `.full` (1000 ms) for inbound AVKit HDR/DV writes, `.brief` (200 ms) otherwise.
    enum StartGrace: Equatable {
        case skip, brief, full
        var budgetMs: Int {
            switch self {
            case .skip:  0
            case .brief: 200
            case .full:  1000
            }
        }
    }
    enum StartSignal: String, Equatable {
        case preGateObserved = "pre-gate (start notification, before gate entry)"
        case preGate = "pre-gate (flag only, no start notification since the criteria write)"
        case inGate = "in-gate"
        case inGateFlagOnly = "in-gate (flag only, start notification missed)"
        case none = "none"
    }
    enum ObservedSwitch: Equatable {
        case settled(startBeforeGateMs: Int, switchMs: Int)
        case running(startBeforeGateMs: Int)
        case endedFlagStillSet(startBeforeGateMs: Int, switchMs: Int)
        case none
    }
    enum PanelRateRelation: Equatable {
        case exact(panelRate: Double), multiple(panelRate: Double, factor: Int), different(panelRate: Double), unmeasured
        func describesSameStateAs(_ other: PanelRateRelation) -> Bool {
            switch (self, other) {
            case (.exact, .exact), (.different, .different), (.unmeasured, .unmeasured): true
            case (.multiple(_, let a), .multiple(_, let b)): a == b
            default: false
            }
        }
        var reachesRequestedRate: Bool {
            switch self {
            case .exact, .multiple: true
            case .different, .unmeasured: false
            }
        }
        var logDescription: String {
            switch self {
            case .exact(let r): String(format: "panel %.3fHz, the requested rate", r)
            case .multiple(let r, let f): String(format: "panel %.3fHz", r) + ", an exact x\(f) multiple of the requested rate"
            case .different(let r): String(format: "panel %.3fHz, neither the requested rate nor a multiple of it", r)
            case .unmeasured: "panel cadence unmeasured (no display-link tick within the freshness window)"
            }
        }
    }

    /// Reads a panel's move to the requested refresh rate out of cadence samples. A panel that already ran at that
    /// rate says nothing about when its output changed mode, so only a move counts, held long enough to be one.
    struct PanelArrival {
        nonisolated static let holdMs = 80
        private var leftRequestedRate = false, reachedAtMs: Int?
        mutating func observe(_ relation: PanelRateRelation, atMs ms: Int) -> Bool {
            switch relation {
            case .different: leftRequestedRate = true; reachedAtMs = nil
            case .multiple: reachedAtMs = nil
            case .unmeasured: break
            case .exact where leftRequestedRate:
                let reached = reachedAtMs ?? ms
                reachedAtMs = reached
                return ms - reached >= Self.holdMs
            case .exact: break
            }
            return false
        }
    }

    /// Stage 2 ceiling. Do not raise to fit measured switches (2779-2898 ms on ATV 4K / tvOS 26.5):
    /// breaking at 2 s lets `loadNative` overlap the remainder of the switch (~820 ms saved).
    nonisolated static let stage2CapMs = 2000
    /// Ceiling for `awaitObservedEnd` (clears measured 2.8 s dynamic-range and 3.55 s rate-only switches).
    nonisolated static let observedEndCapMs = 6000
    /// Bounds post-start probe across measured headroom rise (+2.5 s) and decay (+20 s) on parked-HDR tvOS (#459).
    nonisolated static let playbackProbeWindowMs = 12_000
    nonisolated static let playbackProbeIntervalMs = 250
    /// Clears measured AVFoundation master rejection latency (54-61 ms on device) by an order of magnitude (#459).
    nonisolated static let masterAcceptanceSettleMs = 500
    /// 0.05% separates 23.976 from 24.000 (0.012 Hz at 24 Hz) while tolerating off-nominal panels (50.002 Hz, #449).
    nonisolated static let panelRateTolerance: Double = 0.0005
    /// Six Stage 2 polls (>7 frames at 23.976 Hz) so an HDMI blank cannot hide inside a multiple dwell (#449).
    nonisolated static let panelMultipleDwellMs = 300
    /// Three frames at 23.976 Hz; older ticks indicate a blanked/stopped display link (#449).
    nonisolated static let panelCadenceFreshnessMs = 125
    /// AE#1067: follow-on watch grace after a recorded end whose flag stayed set (stuck 8 s on tvOS 27.2.1).
    nonisolated static let endedSwitchFlagGraceMs = 1000

    // A host can replace our request with a separate one for the same mode.
    nonisolated static func stillOwnsCriteria(_ written: AnyObject?, current: AnyObject?) -> Bool {
        written != nil && current === written
    }

    /// #133 + AE#678: skip only when we wrote identical criteria, never reset, and the manager still holds them.
    nonisolated static func applyOutcome(didApply: Bool, last: AppliedCriteria?, target: AppliedCriteria,
                                         managerHoldsCriteria: Bool = true) -> ApplyResult {
        (didApply && managerHoldsCriteria && last == target) ? .unchanged : (target.isHDR ? .willSwitch : .applied)
    }
    /// Remaining Stage 1 grace after crediting elapsed load time since synchronous engine `apply()` (`.brief` only).
    nonisolated static func effectiveStartGraceMs(startGrace: StartGrace, creditElapsedSinceWrite: Bool,
                                                  writtenAtNanos: UInt64?, gateEntryNanos: UInt64) -> Int {
        guard startGrace == .brief, creditElapsedSinceWrite, let writtenAtNanos else { return startGrace.budgetMs }
        return max(0, startGrace.budgetMs - elapsedMs(fromNanos: writtenAtNanos, toNanos: gateEntryNanos))
    }
    nonisolated static func settleCapMs(cap: SettleCap, startRecorded: Bool) -> Int {
        (cap == .awaitObservedEnd && startRecorded) ? observedEndCapMs : stage2CapMs
    }
    /// DEC-105: one `observedEndCapMs` deadline shared across all gates waiting on the same armed switch.
    nonisolated static func observedEndCap(settleCap: SettleCap, startRecorded: Bool, armGeneration: Int,
                                           nowNanos: UInt64, budget: ObservedEndBudget?) -> (capMs: Int, budget: ObservedEndBudget?) {
        let capMs = settleCapMs(cap: settleCap, startRecorded: startRecorded)
        guard capMs == observedEndCapMs, armGeneration != 0 else { return (capMs, budget) }
        if let budget, budget.armGeneration == armGeneration {
            return (min(capMs, elapsedMs(fromNanos: nowNanos, toNanos: budget.deadlineNanos)), budget)
        }
        return (capMs, ObservedEndBudget(armGeneration: armGeneration, deadlineNanos: nowNanos &+ UInt64(capMs) * 1_000_000))
    }
    /// LIF-106: cancellation-safe wait tick (`try? Task.sleep` spun ~77k iter/s on cancelled waits).
    static func gateTick(milliseconds: Int, isCurrent: () -> Bool) async -> Bool {
        do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return false }
        return isCurrent()
    }
    /// Deadline check (40x50 ms tick-counting stretched 2082-2862 ms under thermal throttling, Sodalite#49).
    nonisolated static func isBudgetSpent(elapsedMs: Int, budgetMs: Int) -> Bool { elapsedMs >= budgetMs }
    /// #289: live `isDisplayCriteriaMatchingEnabled` check; Match Content off means no switch can start.
    nonisolated static func shouldWait(startGrace: StartGrace, matchingEnabled: Bool) -> Bool { startGrace != .skip && matchingEnabled }
    /// Positive `currentEDRHeadroom` wins; when decayed to 1.00 during HDR playback (`potentialEDRHeadroom` reads
    /// flat 1.00 on tvOS 26.5), falls back to process-wide proof for `.engineHDR` or Match Content off (AE#887).
    nonisolated static func panelPresentsHDR(headroomAboveOne: Bool, attribution: CriteriaAttribution,
                                             matchingDisabled: Bool, panelProvenToEngageHDR: Bool) -> Bool {
        headroomAboveOne || ((attribution == .engineHDR || matchingDisabled) && panelProvenToEngageHDR)
    }
    nonisolated static func criteriaAttribution(didApply: Bool, lastCriteriaWasHDR: Bool) -> CriteriaAttribution {
        didApply ? (lastCriteriaWasHDR ? .engineHDR : .engineRateOnly) : .hostDriven
    }
    nonisolated static func shouldProbePanelDuringPlayback(effectiveFormat: VideoFormat, panelPresentedHDRAtLoad: Bool,
                                                           sessionIsPlaying: Bool) -> Bool {
        effectiveFormat != .sdr && !panelPresentedHDRAtLoad && sessionIsPlaying
    }
    nonisolated static func masterAcceptanceProvesPanel(servingHDRMaster: Bool, fellBackToMedia: Bool, sessionIsPlaying: Bool) -> Bool {
        servingHDRMaster && !fellBackToMedia && sessionIsPlaying
    }
    nonisolated static func playbackProbeContinues(elapsedMs: Int, observedHDR: Bool) -> Bool { !observedHDR && elapsedMs < playbackProbeWindowMs }
    nonisolated static func classifyStart(isFirstPoll: Bool, startNotificationFired: Bool, switchInProgress: Bool) -> StartSignal? {
        startNotificationFired ? .inGate : (switchInProgress ? (isFirstPoll ? .preGate : .inGateFlagOnly) : nil)
    }
    /// Runs one immediate poll even when `budgetMs == 0` so an active switch still enters Stage 2.
    nonisolated static func stage1PollVerdict(isFirstPoll: Bool, hasNewEnd: Bool, headroomSettles: Bool,
                                              startNotificationFired: Bool, switchInProgress: Bool,
                                              elapsedMs: Int, budgetMs: Int) -> Stage1PollVerdict {
        if hasNewEnd || headroomSettles { return .settled }
        if let s = classifyStart(isFirstPoll: isFirstPoll, startNotificationFired: startNotificationFired, switchInProgress: switchInProgress) {
            return .started(s)
        }
        return isBudgetSpent(elapsedMs: elapsedMs, budgetMs: budgetMs) ? .noSwitch : .pollAgain
    }
    /// Headroom rises mid-transition (+374 ms into a 2853 ms switch), so a recorded start disqualifies it as an end signal.
    nonisolated static func startPhaseHeadroomSettles(startRecorded: Bool, switchInProgress: Bool) -> Bool { !startRecorded && !switchInProgress }
    nonisolated static func settlePhaseHeadroomSettles(startRecorded: Bool) -> Bool { !startRecorded }
    nonisolated static func entryHeadroomIsSettled(headroomAboveOne: Bool, switchInProgress: Bool) -> Bool { headroomAboveOne && !switchInProgress }
    nonisolated static func endBelongsToInFlightSwitch(switchInFlightAtWrite: Bool, startNotifiedSinceWrite: Bool) -> Bool {
        switchInFlightAtWrite && !startNotifiedSinceWrite
    }
    nonisolated static func recordIsFreshEvidence(recordGeneration: Int, lastSpentGeneration: Int) -> Bool {
        recordGeneration != 0 && recordGeneration != lastSpentGeneration
    }
    /// A gate spends the record it waits on as it opens, and that record's switch keeps running while it waits.
    nonisolated static func recordIsCurrentEvidence(recordGeneration: Int, lastSpentGeneration: Int, gateGeneration: Int?) -> Bool {
        recordGeneration == gateGeneration || recordIsFreshEvidence(recordGeneration: recordGeneration, lastSpentGeneration: lastSpentGeneration)
    }

    nonisolated static func panelRateRelation(requestedRate: Float?, panelNominalRate: Double?) -> PanelRateRelation {
        guard let requested = requestedRate.map(Double.init), requested > 0, requested.isFinite,
              let panel = panelNominalRate, panel > 0, panel.isFinite else { return .unmeasured }
        if abs(panel - requested) <= requested * panelRateTolerance { return .exact(panelRate: panel) }
        let factor = (panel / requested).rounded()
        if factor >= 2, factor <= 16, abs(panel - factor * requested) <= panel * panelRateTolerance {
            return .multiple(panelRate: panel, factor: Int(factor))
        }
        return .different(panelRate: panel)
    }
    /// #449 + AE#950: settles rate-only writes from panel cadence only if the panel did not have to switch
    /// (`preWrite != .different`); compositor cadence updates ~2.4 s before HDMI sink re-lock on LG C2.
    nonisolated static func rateOnlySwitchIsSettled(attribution: CriteriaAttribution, relation: PanelRateRelation,
                                                    heldForMs: Int, preWrite: PanelRateRelation? = nil) -> Bool {
        guard attribution == .engineRateOnly else { return false }
        if case .different = preWrite { return false }
        if case .exact = relation { return true }
        if case .multiple = relation { return heldForMs >= panelMultipleDwellMs }
        return false
    }
    nonisolated static func extendCadenceRun(_ run: PanelCadenceRun?, relation: PanelRateRelation, nowMs: Int) -> PanelCadenceRun {
        if let run, run.relation.describesSameStateAs(relation) { return run }
        return PanelCadenceRun(relation: relation, startedAtMs: nowMs)
    }
    nonisolated static func extendCadenceHistory(_ history: PanelCadenceHistory, relation: PanelRateRelation, nowMs: Int) -> PanelCadenceHistory {
        var next = history
        let run = extendCadenceRun(history.run, relation: relation, nowMs: nowMs)
        if let prev = history.run, prev.startedAtMs != run.startedAtMs {
            next.restarts += 1
            next.longestHeldMs = max(next.longestHeldMs, prev.heldMs(atMs: nowMs))
        }
        next.run = run
        next.longestHeldMs = max(next.longestHeldMs, run.heldMs(atMs: nowMs))
        return next
    }
    /// A start without an end this long ago lost its end, or the panel never tells it.
    nonisolated static func switchMayBeRunning(startedAtNanos: UInt64?, endedAtNanos: UInt64?, nowNanos: UInt64) -> Bool {
        guard let started = startedAtNanos, endedAtNanos.map({ $0 < started }) ?? true else { return false }
        return elapsedMs(fromNanos: started, toNanos: nowNanos) < observedEndCapMs
    }
    /// Requires both start and end to settle (end alone may belong to a prior reset); `switchInProgress` may only veto.
    nonisolated static func observedSwitch(startedAtNanos: UInt64?, endedAtNanos: UInt64?,
                                           gateEntryNanos: UInt64, switchInProgress: Bool) -> ObservedSwitch {
        guard let started = startedAtNanos else { return .none }
        let before = elapsedMs(fromNanos: started, toNanos: gateEntryNanos)
        guard let ended = endedAtNanos, ended >= started else { return .running(startBeforeGateMs: before) }
        let dur = elapsedMs(fromNanos: started, toNanos: ended)
        return switchInProgress ? .endedFlagStillSet(startBeforeGateMs: before, switchMs: dur)
                                : .settled(startBeforeGateMs: before, switchMs: dur)
    }
    /// `panelAtRequestedRate`: the switch that ended is the one this write started, and the panel's own cadence reads
    /// the rate it asked for. Nothing is left that could start a follow-on switch, so only the flag is late.
    nonisolated static func endedSwitchFlagWatch(
        elapsedMs: Int, newStart: Bool, switchInProgress: Bool, panelAtRequestedRate: Bool = false
    ) -> EndedSwitchFlagVerdict? {
        if newStart { return .followOnStart }
        if !switchInProgress { return .flagCleared }
        if panelAtRequestedRate { return .panelArrived }
        return elapsedMs >= endedSwitchFlagGraceMs ? .graceSpent : nil
    }
    nonisolated static func timingSuffix(startSignal: StartSignal, stage1Ms: Int, totalMs: Int,
                                         startBeforeGateMs: Int? = nil, switchMs: Int? = nil) -> String {
        let start = startBeforeGateMs.map { "start \(startSignal.rawValue) \($0)ms before gate entry" }
            ?? "start \(startSignal.rawValue) after \(stage1Ms)ms"
        return "\(start), total \(totalMs)ms\(switchMs.map { ", switch \($0)ms end to end" } ?? "")"
    }
    nonisolated static func elapsedMs(fromNanos start: UInt64, toNanos end: UInt64) -> Int {
        end > start ? Int(Double(end - start) / 1_000_000) : 0
    }
    nonisolated static func elapsedMs(since start: DispatchTime) -> Int {
        elapsedMs(fromNanos: start.uptimeNanoseconds, toNanos: DispatchTime.now().uptimeNanoseconds)
    }
    /// Fixed-shape diagnostic line reporting both headrooms and `hdrHeadroomUsageLimit` (AE#459).
    nonisolated static func panelReadoutLine(
        phase: String, currentEDR: CGFloat, potentialEDR: CGFloat, switching: Bool,
        matching: Bool, hdrEligible: Bool, proven: Bool, headroomLimit: String
    ) -> String {
        "[DisplayCriteria] panel readout \(phase): currentEDR=\(fmt2(Double(currentEDR))) "
        + "potentialEDR=\(fmt2(Double(potentialEDR))) headroomLimit=\(headroomLimit) "
        + "switching=\(switching ? "yes" : "no") matching=\(matching ? "on" : "off") "
        + "hdrEligible=\(hdrEligible ? "yes" : "no") provenHDR=\(proven ? "yes" : "no")"
    }

    private nonisolated static func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
    private nonisolated static func log(_ msg: @autoclosure () -> String) { EngineLog.emitLazy("[DisplayCriteria] \(msg())", category: .engine) }

    init() {}

    func notePanelEngagedHDR(_ evidence: String) {
        guard !panelProvenToEngageHDR else { return }
        Self.log("panel proven to engage HDR (\(evidence)); later sessions trust an accepted HDR write even without a headroom reading")
        panelProvenToEngageHDR = true
    }
    static func forgetPanelProof(_ reason: String) {
        guard panelProvenToEngageHDRInProcess else { return }
        panelProvenToEngageHDRInProcess = false
        Self.log("\(reason) clears the panel's HDR proof; the next session asks the display again")
    }

    private var lastApplied: AppliedCriteria?

    func keepsRateOnlyRequest(for frameRate: Double?) -> Bool {
        guard let lastApplied, !lastApplied.isHDR else { return false }
        // AVPlayer often reports no nominal rate on server HLS.
        guard let rate = frameRate.flatMap(FrameRateSnap.snap) else { return true }
        return Float(rate) == lastApplied.effectiveRate
    }

    // MARK: - Platform handshake runtime

    #if os(tvOS)
    private var lastWrittenCriteria: AVDisplayCriteria?
    private var didApply: Bool { lastWrittenCriteria != nil }
    private var lastCriteriaWasHDR = false
    private let observation = SwitchObservation()
    private var observedEndBudget: ObservedEndBudget?
    private var preWriteCadence: DisplayLinkSampler?
    private var writtenWindow: ObjectIdentifier?
    private var spentArmGeneration = 0
    /// The record a gate is waiting on right now.
    private var gateGeneration: Int?
    private var attribution: CriteriaAttribution { Self.criteriaAttribution(didApply: didApply, lastCriteriaWasHDR: lastCriteriaWasHDR) }

    @discardableResult
    func apply(format: VideoFormat, frameRate: Double?, codecTag: FourCharCode?, omitColorExtensions: Bool,
               cadenceToken: Int? = nil) -> ApplyResult {
        lastCriteriaWasHDR = false
        defer { endPreWriteCadence(token: cadenceToken) }
        guard let window = resolveWindow() else { preWriteRelation = nil; Self.log("skipped: no window"); return .applied }
        let dm = window.avDisplayManager
        // AE#459: log before the Match Content guard so off-matching configs still emit a panel readout.
        logPanelReadout("before apply", window: window)
        guard dm.isDisplayCriteriaMatchingEnabled else {
            preWriteRelation = nil; Self.log("skipped: Match Content disabled (both Dynamic Range AND Frame Rate off)"); return .applied
        }

        // 'dvh1' drives Dolby Vision; 'hvc1' drives HDR10/HLG (and rate-only SDR so Match Frame Rate engages).
        let isHDR = format != .sdr
        let codecType: CMVideoCodecType = codecTag ?? (format == .dolbyVision ? 0x64766831 : kCMVideoCodecType_HEVC)
        let effectiveRate = Float(frameRate ?? 24.0), hasExtensions = isHDR && !omitColorExtensions
        let target = AppliedCriteria(isHDR: isHDR, effectiveRate: effectiveRate, codecType: codecType, hasExtensions: hasExtensions)

        if didApply, let last = lastApplied, last != target {
            Self.log("diag no-skip: signature diverged rate \(last.effectiveRate)->\(target.effectiveRate) codec \(fourccString(last.codecType))->\(fourccString(target.codecType)) hdr \(last.isHDR)->\(target.isHDR) ext \(last.hasExtensions)->\(target.hasExtensions)")
        } else if !didApply, lastApplied == nil {
            Self.log("diag no-skip: no baseline (didApply=false, lastApplied=nil) -> first apply this controller instance (a RESET or a fresh controller cleared it)")
        }
        let managerHoldsCriteria = Self.stillOwnsCriteria(lastWrittenCriteria, current: dm.preferredDisplayCriteria)
        if didApply, !managerHoldsCriteria { Self.log("criteria changed outside the engine since its last SET; writing again") }
        let rateLabel = frameRate.map { String(format: "%.3f", $0) } ?? "default(24)"
        if case .unchanged = Self.applyOutcome(didApply: didApply, last: lastApplied, target: target, managerHoldsCriteria: managerHoldsCriteria) {
            lastCriteriaWasHDR = isHDR
            Self.log("skipped SET reason=unchanged (format=\(format) codec=\(fourccString(codecType)) rate=\(rateLabel))")
            return .unchanged
        }

        let extensions: NSDictionary? = hasExtensions ? [
            kCMFormatDescriptionExtension_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: format == .hlg
                ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
        ] : nil
        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codecType,
                                       width: 3840, height: 2160, extensions: extensions, formatDescriptionOut: &formatDesc)
        guard let desc = formatDesc else { preWriteRelation = nil; return .applied }

        let preWrite = Self.panelRateRelation(requestedRate: effectiveRate,
                                              panelNominalRate: preWriteCadence?.nominalRateNow(freshWithinMs: Self.panelCadenceFreshnessMs))
        let switchInFlight = dm.isDisplayModeSwitchInProgress
        observation.arm()
        let criteria = AVDisplayCriteria(refreshRate: effectiveRate, formatDescription: desc)
        dm.preferredDisplayCriteria = criteria
        // The manager copies on assignment. Only its stored request can identify a later replacement.
        let stored = dm.preferredDisplayCriteria
        lastWrittenCriteria = stored
        preWriteRelation = PreWriteRecord(armGeneration: observation.snapshot().generation, relation: preWrite,
                                          switchInFlight: switchInFlight, writtenAtNanos: DispatchTime.now().uptimeNanoseconds)
        lastCriteriaWasHDR = isHDR; lastApplied = target; writtenWindow = ObjectIdentifier(window)
        Self.log("SET: readback=\(stored == nil ? "nil" : stored === criteria ? "same" : "copy") format=\(format) codec=\(fourccString(codecType)) rate=\(rateLabel) extensions=\(extensions != nil ? "HDR" : "none") before write: \(preWrite.logDescription)\(switchInFlight ? ", a switch already in flight" : ""); \(Self.windowDescription(window))")
        return isHDR ? .willSwitch : .applied
    }

    /// A host that writes the criteria does it before the load, so its switch can be running by then. AVKit writes later:
    /// a switch that runs now is not its own.
    func armSwitchObservation(hostWrites: Bool) { if resolveWindow() != nil { observation.arm(keepingRunning: hostWrites) } }
    /// Hears of a switch that starts before the first load.
    func watchSwitches() { observation.watch() }
    /// A sampler already running goes on for its new owner, and only the owner ends it by token.
    @discardableResult
    func beginPreWriteCadence() -> Int {
        preWriteCadenceToken &+= 1
        if preWriteCadence == nil {
            preWriteCadence = resolveWindow().map { let s = DisplayLinkSampler(); s.start(screen: $0.screen); return s }
        }
        return preWriteCadenceToken
    }
    func endPreWriteCadence(token: Int? = nil) {
        if let token, token != preWriteCadenceToken { return }
        preWriteCadence?.invalidate(); preWriteCadence = nil
    }
    func observedSwitchIsRunning() -> Bool {
        guard let window = resolveWindow() else { return false }
        let snap = observation.snapshot()
        guard Self.recordIsCurrentEvidence(recordGeneration: snap.generation, lastSpentGeneration: spentArmGeneration,
                                           gateGeneration: gateGeneration) else { return false }
        if case .running = Self.observedSwitch(startedAtNanos: snap.startedAt, endedAtNanos: snap.endedAt,
                                               gateEntryNanos: DispatchTime.now().uptimeNanoseconds,
                                               switchInProgress: window.avDisplayManager.isDisplayModeSwitchInProgress) { return true }
        return false
    }
    var criteriaHoldingDescription: String {
        guard didApply else { return "engine wrote no criteria" }
        guard let window = resolveWindow() else { return "no window" }
        let held = Self.stillOwnsCriteria(lastWrittenCriteria, current: window.avDisplayManager.preferredDisplayCriteria)
        let same = writtenWindow == ObjectIdentifier(window)
        return "criteria still set=\(held ? "yes" : "no"), \(same ? "same window as the SET" : "NOT the window of the SET"), \(Self.windowDescription(window))"
    }
    var displayModeSwitchInProgress: Bool { resolveWindow()?.avDisplayManager.isDisplayModeSwitchInProgress ?? false }

    func waitForSwitch(startGrace: StartGrace = .full, consumesRecord: Bool = true,
                       settleCap: SettleCap = .standard, creditElapsedSinceWrite: Bool = false,
                       creditsRunningSwitch: Bool = false, isCurrent: () -> Bool = { true }) async {
        guard startGrace != .skip, let window = resolveWindow() else { return }
        let dm = window.avDisplayManager, screen = window.screen, entry = DispatchTime.now()
        guard Self.shouldWait(startGrace: startGrace, matchingEnabled: dm.isDisplayCriteriaMatchingEnabled) else {
            Self.log("no wait: Match Content disabled, nothing can start a switch (skipped \(startGrace.budgetMs)ms Stage 1 budget)"); return
        }

        let cadence = DisplayLinkSampler()
        cadence.start(screen: screen)
        defer { cadence.invalidate() }
        func elapsed(_ from: DispatchTime = entry) -> Int { Self.elapsedMs(since: from) }
        func hdrStr() -> String { Self.fmt2(Double(screen.currentEDRHeadroom)) }
        func panelRelation() -> PanelRateRelation {
            Self.panelRateRelation(requestedRate: lastApplied?.effectiveRate,
                                   panelNominalRate: cadence.nominalRateNow(freshWithinMs: Self.panelCadenceFreshnessMs))
        }
        func logAbandoned(_ phase: String) { Self.log("gate abandoned \(phase): the load it held was cancelled or superseded") }

        if Self.entryHeadroomIsSettled(headroomAboveOne: observeHeadroom(screen), switchInProgress: dm.isDisplayModeSwitchInProgress) {
            Self.log("no switch needed (EDR headroom \(hdrStr()) at entry, panel not switching)"); return
        }

        var gateSnapshot = observation.snapshot()
        var startSignal = StartSignal.none, stage1Ms = 0
        var preGateStartMs: Int?
        let writeRecord = preWriteRelation.flatMap { $0.armGeneration == gateSnapshot.generation ? $0 : nil }
        let preWrite = writeRecord?.relation
        let freshRecord = Self.recordIsFreshEvidence(recordGeneration: gateSnapshot.generation, lastSpentGeneration: spentArmGeneration)
        let observed: ObservedSwitch = freshRecord
            ? Self.observedSwitch(startedAtNanos: gateSnapshot.startedAt, endedAtNanos: gateSnapshot.endedAt,
                                  gateEntryNanos: entry.uptimeNanoseconds, switchInProgress: dm.isDisplayModeSwitchInProgress)
            : .none
        if consumesRecord { spentArmGeneration = gateSnapshot.generation }
        let recordGeneration = gateSnapshot.generation
        if freshRecord { gateGeneration = recordGeneration }
        defer { if gateGeneration == recordGeneration { gateGeneration = nil } }

        switch observed {
        case .settled where gateSnapshot.startIsCarried:
            // It can have been the switch before the host's, whose own is about to start.
            gateSnapshot.startedAt = nil; gateSnapshot.startIsCarried = false
            Self.log("a switch from before the load ended before the gate opened; looking for one that follows it")
        case .settled(let before, let measured):
            let s = Self.timingSuffix(startSignal: .preGateObserved, stage1Ms: 0, totalMs: elapsed(), startBeforeGateMs: before, switchMs: measured)
            Self.log("switch settled before the gate opened (\(s)); nothing left to wait for"); return
        case .running(let before):
            startSignal = .preGateObserved; preGateStartMs = before
        case .endedFlagStillSet(let before, let measured):
            let watchEntry = DispatchTime.now(), watchFrom = gateSnapshot.endedAt ?? watchEntry.uptimeNanoseconds
            let suffix = Self.timingSuffix(startSignal: .preGateObserved, stage1Ms: 0, totalMs: 0, startBeforeGateMs: before, switchMs: measured)
            watch: while true {
                let sinceEndMs = Self.elapsedMs(fromNanos: watchFrom, toNanos: DispatchTime.now().uptimeNanoseconds)
                let verdict = Self.endedSwitchFlagWatch(
                    elapsedMs: sinceEndMs,
                    newStart: observation.hasNewStart(since: gateSnapshot), switchInProgress: dm.isDisplayModeSwitchInProgress,
                    panelAtRequestedRate: panelRelation().reachesRequestedRate)
                // The one that ended can be the switch before the host's.
                let mayBeFollowed = gateSnapshot.startIsCarried && verdict != .followOnStart && sinceEndMs < StartGrace.brief.budgetMs
                switch mayBeFollowed ? nil : verdict {
                case .followOnStart:
                    Self.log("#1067: a follow-on switch started \(elapsed(watchEntry))ms after the gate opened on an ended one (\(suffix)); waiting for its end")
                    break watch
                case .flagCleared:
                    Self.log("switch settled before the gate opened (\(suffix)); the in-progress flag cleared after \(elapsed())ms"); return
                case .panelArrived:
                    Self.log("switch settled before the gate opened (\(suffix)); the in-progress flag still reads true, but the panel runs at the requested rate after \(elapsed())ms"); return
                case .graceSpent:
                    Self.log("#1067: switch ended before the gate opened (\(suffix)) and the in-progress flag still reads true after \(elapsed())ms with no new start; the flag is stuck, proceeding"); return
                case nil:
                    guard await Self.gateTick(milliseconds: 20, isCurrent: isCurrent) else {
                        logAbandoned("while watching for a follow-on switch after \(elapsed())ms"); return
                    }
                }
            }
            startSignal = .inGate; stage1Ms = elapsed()
        case .none: break
        }

        // Stage 0 (AE#950 round 2): drain a prior in-flight switch so its end cannot settle this write.
        var stage1Entry = entry
        var stage1BudgetMs = Self.effectiveStartGraceMs(
            startGrace: startGrace, creditElapsedSinceWrite: creditElapsedSinceWrite,
            writtenAtNanos: freshRecord ? writeRecord?.writtenAtNanos : nil, gateEntryNanos: entry.uptimeNanoseconds)
        if case .none = observed,
           Self.endBelongsToInFlightSwitch(switchInFlightAtWrite: freshRecord && writeRecord?.switchInFlight == true,
                                           startNotifiedSinceWrite: gateSnapshot.startCount > 0) {
            let stage0Entry = DispatchTime.now()
            var outcome = "ended before the gate opened"
            if gateSnapshot.endCount == 0 {
                outcome = "did not end within \(Self.stage2CapMs)ms"
                while !Self.isBudgetSpent(elapsedMs: elapsed(stage0Entry), budgetMs: Self.stage2CapMs) {
                    if let reason = observation.hasNewStart(since: gateSnapshot) ? "was followed by this write's own start"
                        : observation.hasNewEnd(since: gateSnapshot) ? "ended via modeSwitchEnd"
                        : !dm.isDisplayModeSwitchInProgress ? "ended (in-progress flag cleared)" : (nil as String?) {
                        outcome = "\(reason) after \(elapsed(stage0Entry))ms"; break
                    }
                    guard await Self.gateTick(milliseconds: 20, isCurrent: isCurrent) else {
                        logAbandoned("while the switch in flight at the write ran out after \(elapsed())ms"); return
                    }
                }
            }
            let now = observation.snapshot()
            gateSnapshot.endedAt = now.endedAt; gateSnapshot.endCount = now.endCount
            stage1Entry = DispatchTime.now(); stage1BudgetMs = max(startGrace.budgetMs, StartGrace.full.budgetMs)
            Self.log("#950: a switch was in flight at the write and this write had no start of its own; that switch \(outcome) (\(panelRelation().logDescription)), so its end does not settle this gate, and this write's own switch gets \(stage1BudgetMs)ms to start")
        }

        // Stage 1: wait for a switch to start within `stage1BudgetMs` (always runs one immediate poll).
        if startSignal == .none {
            var isFirstPoll = true
            stage1: while true {
                let switching = dm.isDisplayModeSwitchInProgress, hasNewStart = observation.hasNewStart(since: gateSnapshot)
                let headroomSettles = observeHeadroom(screen) && Self.startPhaseHeadroomSettles(
                    startRecorded: gateSnapshot.startedAt != nil || hasNewStart, switchInProgress: switching)
                switch Self.stage1PollVerdict(
                    isFirstPoll: isFirstPoll, hasNewEnd: observation.hasNewEnd(since: gateSnapshot),
                    headroomSettles: headroomSettles, startNotificationFired: hasNewStart,
                    switchInProgress: switching, elapsedMs: elapsed(stage1Entry), budgetMs: stage1BudgetMs) {
                case .settled:
                    Self.log("settled during start phase (after \(elapsed())ms, EDR headroom \(hdrStr()))"); return
                case .started(let signal): startSignal = signal; break stage1
                case .pollAgain:
                    isFirstPoll = false
                    guard await Self.gateTick(milliseconds: 10, isCurrent: isCurrent) else {
                        logAbandoned("in the start phase after \(elapsed())ms"); return
                    }
                case .noSwitch: break stage1
                }
            }
            stage1Ms = elapsed()
            if startSignal == .none {
                Self.log("no switch started (EDR headroom \(hdrStr()) after \(stage1Ms)ms, budget \(stage1BudgetMs)ms); proceeding"); return
            }
        }

        // Stage 2: wait for switch completion, bounded by `observedEndCap` / `stage2CapMs`.
        func startRecorded() -> Bool { gateSnapshot.startedAt != nil || observation.hasNewStart(since: gateSnapshot) }
        let stage2Entry = DispatchTime.now()
        let cap = Self.observedEndCap(settleCap: settleCap, startRecorded: startRecorded(), armGeneration: gateSnapshot.generation,
                                      nowNanos: stage2Entry.uptimeNanoseconds, budget: observedEndBudget)
        observedEndBudget = cap.budget
        // `prepareDisplay` started this switch before the gate opened, so part of the cap has already run.
        let capMs = creditsRunningSwitch ? max(0, cap.capMs - (preGateStartMs ?? 0)) : cap.capMs
        func timing() -> String {
            let now = observation.snapshot()
            let switchMs = now.startedAt.flatMap { s in now.endedAt.flatMap { $0 >= s ? Self.elapsedMs(fromNanos: s, toNanos: $0) : nil } }
            return Self.timingSuffix(startSignal: startSignal, stage1Ms: stage1Ms, totalMs: elapsed(),
                                     startBeforeGateMs: preGateStartMs, switchMs: switchMs)
        }

        var cadenceHistory = PanelCadenceHistory(), reportedSwitchedReading = false, carriedEndSeenAtMs: Int?
        while !Self.isBudgetSpent(elapsedMs: elapsed(stage2Entry), budgetMs: capMs) {
            guard await Self.gateTick(milliseconds: 50, isCurrent: isCurrent) else {
                logAbandoned("while waiting for the end (\(timing()))"); return
            }
            if creditsRunningSwitch, panelArrivedInRunningSwitch {
                Self.log("the panel is in the requested mode (\(timing())); loading beside the rest of the switch"); return
            }
            let stage2Ms = elapsed(stage2Entry), relation = panelRelation()
            cadenceHistory = Self.extendCadenceHistory(cadenceHistory, relation: relation, nowMs: stage2Ms)
            let heldMs = cadenceHistory.run?.heldMs(atMs: stage2Ms) ?? 0
            if observation.hasNewEnd(since: gateSnapshot) {
                if gateSnapshot.startIsCarried, !observation.hasNewStart(since: gateSnapshot) {
                    // The end can be that of the switch before the host's.
                    carriedEndSeenAtMs = carriedEndSeenAtMs ?? stage2Ms
                    if stage2Ms - (carriedEndSeenAtMs ?? stage2Ms) < StartGrace.brief.budgetMs { continue }
                }
                Self.log("switch settled via modeSwitchEnd (\(timing()), \(relation.logDescription))"); return
            }
            let attr = attribution
            if !reportedSwitchedReading, attr == .engineRateOnly, let preWrite,
               Self.rateOnlySwitchIsSettled(attribution: attr, relation: relation, heldForMs: heldMs),
               !Self.rateOnlySwitchIsSettled(attribution: attr, relation: relation, heldForMs: heldMs, preWrite: preWrite) {
                reportedSwitchedReading = true
                Self.log("#950: \(relation.logDescription) after \(stage2Ms)ms of the wait, but before the write it read \(preWrite.logDescription); the panel switched to it and the sink may still be re-locking, so waiting for the end")
            }
            if Self.rateOnlySwitchIsSettled(attribution: attr, relation: relation, heldForMs: heldMs, preWrite: preWrite) {
                let dwell: String = if case .multiple = relation { ", held unbroken for \(heldMs)ms" } else { "" }
                Self.log("rate-only criteria already satisfied (\(timing()), \(relation.logDescription)\(dwell); released \(capMs - elapsed(stage2Entry))ms before the \(capMs)ms cap)"); return
            }
            if observeHeadroom(screen), Self.settlePhaseHeadroomSettles(startRecorded: startRecorded()) {
                Self.log("switch settled via EDR (\(timing()), headroom \(hdrStr()))"); return
            }
            if !dm.isDisplayModeSwitchInProgress {
                let msg: String = switch attr {
                case .engineRateOnly: "rate-only switch settled (\(timing()), SDR, \(relation.logDescription), EDR headroom 1.0 as expected)"
                case .engineHDR: panelProvenToEngageHDR
                    ? "switch ended (\(timing())) at EDR headroom 1.0; this panel is proven to engage HDR, so it was already in the target mode and no transition raised the headroom"
                    : "WARN switch ended (\(timing())) at EDR headroom 1.0 and this panel has never been observed engaging HDR: rate-only matching, or a real dynamic-range handshake failure"
                case .hostDriven: "host switch ended (\(timing()), EDR headroom 1.0; engine wrote no criteria this session, target range unknown)"
                }
                Self.log(msg); return
            }
        }

        let capDetail: String = switch attribution {
        case .engineRateOnly: "engine rate-only criteria, switch never reported end, panel may still be mid-switch; \(panelRelation().logDescription); \(cadenceHistory.logDescription)"
        case .engineHDR: startRecorded()
            ? "engine HDR criteria, switch started and not yet ended, panel still mid-switch"
            : panelProvenToEngageHDR
            ? "engine HDR criteria on a panel proven to engage HDR, so most likely already in the target mode"
            : "engine HDR criteria, switch not observable, likely DV"
        case .hostDriven: "engine wrote no criteria this session, switch not observable"
        }
        Self.log("proceed after cap (\(timing()); \(capDetail); EDR headroom \(hdrStr()))")
    }

    /// Measures active HDMI refresh rate over `ticks` display-link callbacks (~0.7 s at 60 Hz, 1.2 s timeout).
    func measureRefreshRate(ticks: Int = 40) async -> (measured: Double, nominal: Double)? {
        guard let window = resolveWindow() else { return nil }
        let sampler = DisplayLinkSampler()
        sampler.start(screen: window.screen)
        await sampler.waitForTicks(ticks, timeoutMs: 1200)
        return sampler.finish()
    }

    func hdrWriteExpectedToEngagePanel() -> Bool {
        resolveWindow().map { $0.avDisplayManager.isDisplayCriteriaMatchingEnabled && AVPlayer.eligibleForHDRPlayback } ?? false
    }
    func currentPanelIsHDR() -> Bool {
        guard let window = resolveWindow() else { return false }
        return Self.panelPresentsHDR(
            headroomAboveOne: observeHeadroom(window.screen), attribution: attribution,
            matchingDisabled: !window.avDisplayManager.isDisplayCriteriaMatchingEnabled,
            panelProvenToEngageHDR: panelProvenToEngageHDR && AVPlayer.eligibleForHDRPlayback)
    }
    func probePanelDuringPlayback() async -> Bool {
        guard let window = resolveWindow() else { return false }
        let started = DispatchTime.now()
        var samples = 0, maxHeadroom = 0.0, observedHDR = false
        while !Task.isCancelled, Self.playbackProbeContinues(elapsedMs: Self.elapsedMs(since: started), observedHDR: observedHDR) {
            samples += 1
            maxHeadroom = max(maxHeadroom, Double(window.screen.currentEDRHeadroom))
            observedHDR = observeHeadroom(window.screen)
            if !observedHDR { try? await Task.sleep(for: .milliseconds(Self.playbackProbeIntervalMs)) }
        }
        guard !Task.isCancelled else { return false }
        let ms = Self.elapsedMs(since: started), headroom = Self.fmt2(maxHeadroom)
        Self.log(observedHDR
            ? "playback probe: panel reports HDR after \(ms)ms (headroom \(headroom), \(samples) samples)"
            : "playback probe: no HDR reading in \(ms)ms (max headroom \(headroom), \(samples) samples); this panel does not raise the EDR headroom for HDR content, so the session keeps its SDR label")
        return observedHDR
    }
    func reset() {
        guard let written = lastWrittenCriteria else { return }
        // Both panel logging and the criteria write can synchronously call the host.
        lastWrittenCriteria = nil
        lastApplied = nil
        preWriteRelation = nil
        guard let window = resolveWindow() else { return }
        logPanelReadout("before reset", window: window)
        guard Self.stillOwnsCriteria(written, current: window.avDisplayManager.preferredDisplayCriteria) else { return }
        window.avDisplayManager.preferredDisplayCriteria = nil
        Self.log("RESET")
    }
    private func observeHeadroom(_ screen: UIScreen) -> Bool {
        guard screen.currentEDRHeadroom > 1.001 else { return false }
        if !panelProvenToEngageHDR {
            Self.log("panel proven to engage HDR (headroom \(Self.fmt2(Double(screen.currentEDRHeadroom)))); later sessions trust an accepted HDR write even after the headroom decays")
            panelProvenToEngageHDR = true
        }
        return true
    }
    /// Watches a switch `prepareDisplay` started, whose first second is over before the load's own gate opens. Headroom
    /// rises for a moment early in a switch to HDR and falls again, which proves the panel engages HDR. The refresh rate
    /// moves to the requested one at the instant the output takes the new mode, well before the switch reports its end.
    func watchPreparedSwitch() async {
        guard let window = resolveWindow() else { return }
        let generation = observation.snapshot().generation
        let cadence = DisplayLinkSampler()
        cadence.start(screen: window.screen)
        defer { cadence.invalidate() }
        var arrival = PanelArrival()
        let started = DispatchTime.now()
        while !Self.isBudgetSpent(elapsedMs: Self.elapsedMs(since: started), budgetMs: Self.preparedSwitchWatchMs) {
            _ = observeHeadroom(window.screen)
            let ms = Self.elapsedMs(since: started)
            let relation = Self.panelRateRelation(
                requestedRate: lastApplied?.effectiveRate,
                panelNominalRate: cadence.nominalRateNow(freshWithinMs: Self.panelCadenceFreshnessMs))
            if arrival.observe(relation, atMs: ms) {
                arrivedGeneration = generation
                Self.log("panel took the requested mode \(ms)ms into a prepared switch (\(relation.logDescription))")
                return
            }
            guard await Self.gateTick(milliseconds: 20, isCurrent: { true }) else { return }
        }
    }
    nonisolated static let preparedSwitchWatchMs = 2500
    /// The running switch has already brought the panel to the mode its criteria ask for.
    var panelArrivedInRunningSwitch: Bool {
        didApply && arrivedGeneration == observation.snapshot().generation
    }

    /// Deliberately bypasses `observeHeadroom` so diagnostic readouts never latch routing proof.
    private func logPanelReadout(_ phase: String, window: UIWindow) {
        let dm = window.avDisplayManager
        EngineLog.emitLazy(Self.panelReadoutLine(
            phase: phase, currentEDR: window.screen.currentEDRHeadroom, potentialEDR: window.screen.potentialEDRHeadroom,
            switching: dm.isDisplayModeSwitchInProgress, matching: dm.isDisplayCriteriaMatchingEnabled,
            hdrEligible: AVPlayer.eligibleForHDRPlayback, proven: panelProvenToEngageHDR,
            headroomLimit: Self.headroomLimitLabel(window.traitCollection)), category: .engine)
    }
    private static func headroomLimitLabel(_ traits: UITraitCollection) -> String {
        guard #available(tvOS 26.0, *) else { return "n/a" }
        switch traits.hdrHeadroomUsageLimit {
        case .active: return "active"
        case .inactive: return "inactive"
        case .unspecified: return "unspecified"
        @unknown default: return "unknown"
        }
    }
    private static func windowDescription(_ window: UIWindow) -> String {
        "window key=\(window.isKeyWindow ? "yes" : "no") (\(window.windowScene?.windows.count ?? 0) in its scene)"
    }
    private func resolveWindow() -> UIWindow? {
        if let provider = Self.windowProvider, let win = provider() as? UIWindow { return win }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first
    }
    #else
    @discardableResult
    func apply(format: VideoFormat, frameRate: Double?, codecTag: FourCharCode?, omitColorExtensions: Bool,
               cadenceToken: Int? = nil) -> ApplyResult {
        #if DEBUG
        lastApplied = AppliedCriteria(isHDR: format != .sdr, effectiveRate: Float(frameRate ?? 24),
                                      codecType: codecTag ?? kCMVideoCodecType_HEVC, hasExtensions: format != .sdr && !omitColorExtensions)
        #endif
        preWriteRelation = nil; return .applied
    }
    func armSwitchObservation(hostWrites: Bool) {}
    func watchSwitches() {}
    @discardableResult func beginPreWriteCadence() -> Int { preWriteCadenceToken &+= 1; return preWriteCadenceToken }
    func endPreWriteCadence(token: Int? = nil) {}
    func observedSwitchIsRunning() -> Bool { false }
    var criteriaHoldingDescription: String { "n/a" }
    var displayModeSwitchInProgress: Bool { false }
    func waitForSwitch(startGrace: StartGrace = .full, consumesRecord: Bool = true, settleCap: SettleCap = .standard,
                       creditElapsedSinceWrite: Bool = false, creditsRunningSwitch: Bool = false,
                       isCurrent: () -> Bool = { true }) async {}
    func watchPreparedSwitch() async {}
    var panelArrivedInRunningSwitch: Bool { false }
    func measureRefreshRate(ticks: Int = 40) async -> (measured: Double, nominal: Double)? { nil }
    func hdrWriteExpectedToEngagePanel() -> Bool { false }
    func currentPanelIsHDR() -> Bool { false }
    func probePanelDuringPlayback() async -> Bool { false }
    func reset() { lastApplied = nil }
    #endif
}

/// What the display's mode-switch notifications have told since the last `arm`.
struct SwitchRecord {
    struct Snapshot {
        var startedAt: UInt64? = nil, endedAt: UInt64? = nil
        var startCount = 0, endCount = 0, generation = 0
        /// The start is that of a switch from before the `arm`.
        var startIsCarried = false
    }
    private(set) var state = Snapshot()
    /// Of any switch, also from before the last `arm`.
    private var latestStart: UInt64?, latestEnd: UInt64?

    mutating func arm(keepingRunning: Bool, now: UInt64) {
        let running = keepingRunning && DisplayCriteriaController.switchMayBeRunning(
            startedAtNanos: latestStart, endedAtNanos: latestEnd, nowNanos: now)
        state = Snapshot(startedAt: running ? latestStart : nil, startCount: running ? 1 : 0,
                         generation: state.generation + 1, startIsCarried: running)
    }
    mutating func note(isStart: Bool, now: UInt64) {
        guard isStart else { state.endedAt = now; state.endCount += 1; latestEnd = now; return }
        // The switch from before the load is over, and this is the one to wait for.
        if state.startIsCarried, state.endedAt != nil { state.startedAt = nil; state.endedAt = nil; state.startIsCarried = false }
        state.startedAt = state.startedAt ?? now; state.startCount += 1; latestStart = now
    }
    func hasNewStart(since s: Snapshot) -> Bool { state.startCount > s.startCount }
    /// Not an end that another start has followed: `note` cleared it.
    func hasNewEnd(since s: Snapshot) -> Bool { state.endCount > s.endCount && state.endedAt != nil }
}

#if os(tvOS)
/// Lock-guarded observer for `AVDisplayManager` mode-switch notifications armed ahead of criteria writes (#339).
private final class SwitchObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var record = SwitchRecord()
    private var tokens: [NSObjectProtocol] = []
    /// `object: nil` is load-bearing: tvOS posts both notifications from `AVSharedDisplayManager`, not `window.avDisplayManager`.
    func arm(keepingRunning: Bool = false) {
        lock.withLock { record.arm(keepingRunning: keepingRunning, now: DispatchTime.now().uptimeNanoseconds) }
        watch()
    }
    func watch() {
        guard lock.withLock({ tokens.isEmpty }) else { return }
        let pairs: [(Notification.Name, Bool)] = [(.AVDisplayManagerModeSwitchStart, true), (.AVDisplayManagerModeSwitchEnd, false)]
        let registered = pairs.map { name, isStart in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.note(isStart: isStart) }
        }
        lock.withLock { tokens = registered }
    }
    private func note(isStart: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { record.note(isStart: isStart, now: now) }
    }
    func snapshot() -> SwitchRecord.Snapshot { lock.withLock { record.state } }
    func hasNewStart(since s: SwitchRecord.Snapshot) -> Bool { lock.withLock { record.hasNewStart(since: s) } }
    func hasNewEnd(since s: SwitchRecord.Snapshot) -> Bool { lock.withLock { record.hasNewEnd(since: s) } }
    deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
}

/// Times display-link ticks for active HDMI refresh-rate measurement and live cadence reads.
@MainActor
private final class DisplayLinkSampler: NSObject {
    private var link: CADisplayLink?
    private var firstTimestamp: CFTimeInterval = 0, lastTimestamp: CFTimeInterval = 0, nominalDuration: CFTimeInterval = 0
    private var lastTickNanos: UInt64 = 0
    private(set) var tickCount = 0
    private var targetTicks: Int?
    private var waiter: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    func start(screen: UIScreen) {
        link = screen.displayLink(withTarget: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        nominalDuration = link.targetTimestamp - link.timestamp
        if tickCount == 0 { firstTimestamp = link.timestamp }
        lastTimestamp = link.timestamp
        lastTickNanos = DispatchTime.now().uptimeNanoseconds
        tickCount += 1
        if let target = targetTicks, tickCount >= target { resumeWaiter() }
    }

    /// Event-driven wait until `target` ticks arrive, `timeoutMs` elapses, or the task is cancelled.
    func waitForTicks(_ target: Int, timeoutMs: Int = 1200) async {
        guard link != nil, tickCount < target, !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                guard link != nil, tickCount < target, !Task.isCancelled else { cont.resume(); return }
                resumeWaiter()
                targetTicks = target; waiter = cont
                timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(timeoutMs))
                    guard !Task.isCancelled else { return }
                    self?.resumeWaiter()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter() }
        }
    }

    private func resumeWaiter() {
        timeoutTask?.cancel(); timeoutTask = nil; targetTicks = nil
        if let cont = waiter { waiter = nil; cont.resume() }
    }
    func nominalRateNow(freshWithinMs: Int) -> Double? {
        guard tickCount > 0, nominalDuration > 0 else { return nil }
        let age = DisplayCriteriaController.elapsedMs(fromNanos: lastTickNanos, toNanos: DispatchTime.now().uptimeNanoseconds)
        return age <= freshWithinMs ? 1.0 / nominalDuration : nil
    }
    func invalidate() { link?.invalidate(); link = nil; resumeWaiter() }
    func finish() -> (measured: Double, nominal: Double)? {
        invalidate()
        guard tickCount >= 2, lastTimestamp > firstTimestamp else { return nil }
        return (Double(tickCount - 1) / (lastTimestamp - firstTimestamp), nominalDuration > 0 ? 1.0 / nominalDuration : 0)
    }
}
#endif
