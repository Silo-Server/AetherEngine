import AVFoundation
import Foundation
import os

// MARK: - AirPlay Playlist & Route Hop Policy (#86, #227, AE#1150, AE#1213, AE#1217)

/// Pure playlist and route-hop policy for wireless AirPlay loopback rewrites.
enum AirPlayPlaylistDecision {
    enum ReceiverPlaylist: Equatable { case master, reducedMaster, media }
    enum RouteChangeHop: Equatable { case rebuild, swapItem }
    enum ReceiverStart: Equatable { case started, refused, keepWatching }

    static let refusalGraceSeconds: Double = 2.5
    static let startedClockAdvance: Double = 0.5

    static func playlistForReceiver(servingMasterPlaylist: Bool, sourceIsHDR: Bool, receiverRefusedHDRMaster: Bool = false,
                                    appInBackground: Bool = false, receiverAcceptedHDRMaster: Bool = false,
                                    receiverTookReducedMaster: Bool = false) -> ReceiverPlaylist {
        guard servingMasterPlaylist else { return .media }
        guard sourceIsHDR else { return .master }
        if receiverRefusedHDRMaster { return .media }
        if receiverTookReducedMaster { return .reducedMaster }
        return appInBackground && !receiverAcceptedHDRMaster ? .media : .master
    }

    static func carriesSubtitleRenditions(_ playlist: ReceiverPlaylist) -> Bool { playlist != .media }

    /// What a receiver gets after it refused `playlist`. A master with a Dolby Vision brand is offered once
    /// more without it, which keeps HDR10 and the subtitle renditions; the media playlist carries neither.
    static func playlistAfterRefusal(of playlist: ReceiverPlaylist, masterCarriesSupplementalCodecs: Bool,
                                     appInBackground: Bool) -> ReceiverPlaylist {
        playlist == .master && masterCarriesSupplementalCodecs && !appInBackground ? .reducedMaster : .media
    }
    static func routeChangeNeedsReload(isRemoteHLSBypass: Bool, bypassServesLoopbackOrigin: Bool) -> Bool {
        isRemoteHLSBypass ? bypassServesLoopbackOrigin : true
    }

    static func routeChangeHop(sequentialOrigin: Bool, isLive: Bool, isCustomSource: Bool, customSourceIsSeekable: Bool,
                               toWirelessReceiver: Bool, hasLocalItem: Bool = false) -> RouteChangeHop {
        if (sequentialOrigin || toWirelessReceiver || (!toWirelessReceiver && hasLocalItem)) && !isLive { return .swapItem }
        return isCustomSource && !customSourceIsSeekable ? .swapItem : .rebuild
    }

    static func localItemStillServed(rememberedMaster: Bool?, servingMasterNow: Bool?) -> Bool {
        guard let rememberedMaster, let servingMasterNow else { return false }
        return rememberedMaster == servingMasterNow
    }

    static func receiverStartIsJudgeable(itemFailed: Bool, sessionErrored: Bool) -> Bool { !itemFailed && !sessionErrored }

    static func receiverStart(elapsed: Double, clockAdvanced: Double, receiverFetchedSegment: Bool,
                              pausedAgainstIntentFor: Double, deadline: Double) -> ReceiverStart {
        if receiverFetchedSegment || clockAdvanced >= startedClockAdvance { return .started }
        return (pausedAgainstIntentFor >= refusalGraceSeconds || elapsed >= deadline) ? .refused : .keepWatching
    }

    static func receiverURL(base: URL, lanIP: String, playlist: ReceiverPlaylist) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.host = lanIP
        if playlist != .master {
            var parts = (components?.path ?? "").split(separator: "/", omittingEmptySubsequences: true)
            if !parts.isEmpty { parts.removeLast() }
            components?.path = "/" + (parts + [playlist == .media ? "media.m3u8" : "master_hdr.m3u8"]).joined(separator: "/")
        }
        return components?.url
    }
}

// MARK: - Master Playlist Fallback (#98, #130, AE#535, AE#667, AE#682, AE#849, AE#887)

struct DisplayRejection: Sendable, Equatable { let code: Int; let message: String; let domain: String? }

enum MasterReoffer { case unused, due, spent }

enum MasterFallbackDecision {
    static func isDisplayRejectionCode(_ code: Int) -> Bool { code == -11868 || code == -11848 }

    /// An HDR master can be refused only because the display was still switching to HDR. The load that offered it early
    /// offers it once more at the end of the switch before it gives the master up.
    static func reoffersMasterAfterSwitch(
        code: Int, servedMasterIsHDR: Bool, loadInFlight: Bool, switchRunning: Bool, reoffer: MasterReoffer
    ) -> Bool {
        isDisplayRejectionCode(code) && servedMasterIsHDR && loadInFlight && switchRunning && reoffer == .unused
    }

    static func shouldLatchPanelRefusal(code: Int, servedMasterIsHDR: Bool, displayEligibleForHDRNow: Bool,
                                        displaySwitchInProgress: Bool, panelEngagesHDROnDemand: Bool = false,
                                        hostAssertsPanelHDR: Bool = false) -> Bool {
        isDisplayRejectionCode(code) && servedMasterIsHDR && displayEligibleForHDRNow && !displaySwitchInProgress
            && !panelEngagesHDROnDemand && !hostAssertsPanelHDR
    }

    static func isMasterRejectionCode(_ code: Int) -> Bool { isDisplayRejectionCode(code) || code == -1002 }

    static func isMasterRejection(_ error: NSError, mediaErrorCodes: [Int] = [], iFramePlaylistWithheld: Bool = false) -> Bool {
        if iFramePlaylistWithheld, isWithheldIFramePlaylistFailure(error) { return true }
        guard !mediaErrorCodes.contains(-12642) else { return false }
        var current: NSError? = error
        for _ in 0..<8 {
            guard let value = current else { break }
            if value.domain == "CoreMediaErrorDomain", value.code == -12642 { return false }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return isMasterRejectionCode(error.code)
    }

    static func isWithheldIFramePlaylistFailure(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain && error.code == NSURLErrorFileDoesNotExist
    }

    static func rejectionCode(for error: NSError, iFramePlaylistWithheld: Bool) -> Int {
        iFramePlaylistWithheld && isWithheldIFramePlaylistFailure(error) ? -11848 : error.code
    }

    static func shouldFallBackToMediaPlaylist(errorCode: Int, servingMasterPlaylist: Bool, alreadyFellBack: Bool) -> Bool {
        isMasterRejectionCode(errorCode) && servingMasterPlaylist && !alreadyFellBack
    }

    static func audioSwitchKeepsMediaRoute(outgoingServingMaster: Bool, outgoingMasterRefusedByDisplay: Bool) -> Bool {
        !outgoingServingMaster && outgoingMasterRefusedByDisplay
    }
}

// MARK: - Cold DV/HDR Startup Readiness Gate (Sodalite #35, AE#169, AE#1143)

enum StartupReadiness: Sendable, Equatable { case ready, dead, timedOut, awaitingData }
struct StartupGateFailure: LocalizedError { let message: String; var errorDescription: String? { message } }
enum StartupGateAction: Sendable, Equatable { case proceed, reloadMaster, fallBackToMedia, keepAwaitingData, giveUp }

enum StartupReadinessGate {
    static let masterAttempts = 2
    static let maxDataWaitRounds = 8

    static func mediaFallbackLoss(masterCarriesSupplementalCodecs: Bool) -> String {
        masterCarriesSupplementalCodecs
            ? "HDR10 base; DV upgrade and subtitle renditions dropped this session"
            : "same video; subtitle renditions dropped this session"
    }

    static func timeoutOutcome(hasLoadedMedia: Bool) -> StartupReadiness { hasLoadedMedia ? .timedOut : .awaitingData }

    static func nextAction(outcome: StartupReadiness, attempt: Int, masterAttempts: Int = masterAttempts,
                           masterAlreadyFellBack: Bool, hasMediaFallbackURL: Bool, dataWaitRounds: Int = 0,
                           maxDataWaitRounds: Int = maxDataWaitRounds, productionFinished: Bool = false,
                           refusedByDisplay: Bool = false) -> StartupGateAction {
        if outcome == .ready { return .proceed }
        if refusedByDisplay { return !masterAlreadyFellBack && hasMediaFallbackURL ? .fallBackToMedia : .giveUp }
        if outcome == .awaitingData && dataWaitRounds < maxDataWaitRounds && !productionFinished { return .keepAwaitingData }
        if attempt < masterAttempts { return .reloadMaster }
        return !masterAlreadyFellBack && hasMediaFallbackURL ? .fallBackToMedia : .giveUp
    }
}

// MARK: - Item Failure Disposition (AE#1151)

/// Which AVPlayerItem signal a host is asking about (AE#1151).
public enum ItemFailureEvent: Sendable, Hashable {
    /// `AVPlayerItem.status` turned `.failed`.
    case statusFailed
    /// `AVPlayerItem.failedToPlayToEndTimeNotification` arrived.
    case failedToPlayToEnd
}

/// What the engine does with a failure of the item it is playing (AE#1151).
/// Only `.notCurrentItem` belongs to the host; every other case is resolved by the engine.
public enum ItemFailureDisposition: Sendable, Equatable {
    case absorbed(Reason), confirming, surfaced, notCurrentItem
    public enum Reason: Sendable, Equatable { case readinessGate, displayRejection, originRefusal, stereoRefusal, softwarePath }
}

enum ItemFailureRoute: Equatable {
    case readinessGate, originRefusal, displayRejection(code: Int), stereoRefusal, softwarePath
    case surface, confirmAfterPlayback, reviveEndFailure, confirmStartupEndFailure

    var disposition: ItemFailureDisposition {
        switch self {
        case .readinessGate: return .absorbed(.readinessGate)
        case .originRefusal: return .absorbed(.originRefusal)
        case .displayRejection: return .absorbed(.displayRejection)
        case .stereoRefusal: return .absorbed(.stereoRefusal)
        case .softwarePath: return .absorbed(.softwarePath)
        case .surface: return .surfaced
        case .confirmAfterPlayback, .reviveEndFailure, .confirmStartupEndFailure: return .confirming
        }
    }
}

// MARK: - Native Subtitle Selection State (AE#1141)

/// Where a native subtitle selection stands (AE#1141), published by `AetherEngine.nativeSubtitleSelectionState`.
public enum NativeSubtitleSelectionState: Equatable, Sendable {
    case idle, preparing(ordinal: Int), selected(ordinal: Int), refused(ordinal: Int)

    /// The rendition this state is about, nil for `idle`.
    public var ordinal: Int? {
        switch self {
        case .idle: return nil
        case .preparing(let ordinal), .selected(let ordinal), .refused(let ordinal): return ordinal
        }
    }

    /// Whether an empty legible selection means the viewer turned subtitles off.
    public var emptySelectionMeansOff: Bool {
        switch self {
        case .idle, .selected: return true
        case .preparing, .refused: return false
        }
    }
}

// MARK: - Audible Readback Formatting (AE#458, AE#726)

enum AudibleSelectionReadback {
    struct Option: Equatable, Sendable { let displayName: String; let languageTag: String? }

    static func line(served: String?, declaredUntagged: Bool = false, servingMaster: Bool,
                     groupPresent: Bool, options: [Option], selected: Option?) -> String {
        var parts = [
            "[AetherEngine] AE#458 audible readback: served=\(served ?? (declaredUntagged ? "untagged" : "none"))",
            servingMaster ? "master" : "media playlist",
        ]
        guard groupPresent, !options.isEmpty else {
            parts.append(served != nil || declaredUntagged
                ? "no audible group (AVKit labels the track Not Specified)" : "no audible group, as declared")
            return parts.joined(separator: ", ")
        }
        parts.append("options=\(options.count)")
        parts.append("resolved=\(selected.map(describe) ?? "none")")
        if let served, let selected, !AetherEngine.languageMatches(selected.languageTag, served) {
            parts.append("MISMATCH (served \(served), resolved \(selected.languageTag ?? "none"))")
        }
        let listed = options.prefix(4)
        var list = listed.map(describe).joined(separator: " ")
        if options.count > listed.count { list += " +\(options.count - listed.count) more" }
        parts.append("all=[\(list)]")
        return parts.joined(separator: ", ")
    }

    private static func describe(_ option: Option) -> String {
        "\"\(option.displayName.isEmpty ? "unnamed" : option.displayName)\" (\(option.languageTag ?? "no tag"))"
    }
}

// MARK: - Seek Window & Resume Intent (AE#292, AE#491)

enum SeekWindow {
    static func isOpen(requested: UInt64, settled: UInt64) -> Bool { requested != settled }
    static func loopMayRead(isPlaying: Bool, windowOpen: Bool) -> Bool { isPlaying && !windowOpen }
    static func admitsPacket(readGeneration: UInt64, liveGeneration: UInt64, windowOpen: Bool) -> Bool {
        readGeneration == liveGeneration && !windowOpen
    }
    static func closes(settling generation: UInt64, live: UInt64) -> Bool { generation == live }
}

enum SeekResumeIntent {
    static func resolve(isPlaying: Bool, seekInFlight: Bool, inFlightIntent: Bool) -> Bool {
        seekInFlight ? inFlightIntent : isPlaying
    }
}

// MARK: - Live Audio Selection (AE#1100)

final class LiveAudioSelection: @unchecked Sendable {
    struct Snapshot { let streamIndex: Int32; let decoder: (any SoftwareAudioProducing)?; let timeBaseSeconds: Double }
    private let state: OSAllocatedUnfairLock<Snapshot>

    init(streamIndex: Int32, decoder: (any SoftwareAudioProducing)?, timeBaseSeconds: Double) {
        state = OSAllocatedUnfairLock(uncheckedState: Snapshot(
            streamIndex: streamIndex, decoder: decoder, timeBaseSeconds: timeBaseSeconds))
    }

    var snapshot: Snapshot { state.withLockUnchecked { $0 } }

    func replace(streamIndex: Int32, decoder: (any SoftwareAudioProducing)?, timeBaseSeconds: Double) {
        state.withLockUnchecked {
            $0 = Snapshot(streamIndex: streamIndex, decoder: decoder, timeBaseSeconds: timeBaseSeconds)
        }
    }

    nonisolated static func alternateStreams(audioTracks: [(index: Int32, timeBaseSeconds: Double)], reference: Int32) -> [Int32: Double] {
        guard reference >= 0 else { return [:] }
        var out: [Int32: Double] = [:]
        for track in audioTracks where track.index != reference && track.timeBaseSeconds > 0 {
            out[track.index] = track.timeBaseSeconds
        }
        return out
    }
}

// MARK: - Timeline Gap Observer

@MainActor
final class TimelineGapObserver {
    static let settleSeconds: Double = 0.3
    private weak var item: AVPlayerItem?
    private var jumpObserver: NSObjectProtocol? = nil, pending: Task<Void, Never>? = nil

    init(item: AVPlayerItem, origin: Double, settleSeconds: Double = TimelineGapObserver.settleSeconds,
         onGap: @escaping @MainActor (Double) -> Void) {
        self.item = item
        jumpObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending?.cancel()
                let landed = self.item?.currentTime().seconds ?? .nan
                self.pending = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(settleSeconds))
                    guard !Task.isCancelled, landed.isFinite,
                          let target = AetherEngine.timelineGapTarget(seekTo: landed, origin: origin) else { return }
                    onGap(target)
                }
            }
        }
    }

    func detach() {
        pending?.cancel(); pending = nil
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
        jumpObserver = nil; item = nil
    }
}

// MARK: - Item Death Revive Gate (#93)

struct ItemDeathReviveGate {
    let maxAttempts: Int
    private(set) var attempts = 0
    private var lastPosition: Double?
    private let progressEpsilon: Double = 0.5

    init(maxAttempts: Int) { self.maxAttempts = maxAttempts }

    mutating func admit(position: Double) -> Bool {
        if let last = lastPosition, abs(position - last) > progressEpsilon { attempts = 0 }
        lastPosition = position; attempts += 1
        return attempts <= maxAttempts
    }
}

extension AetherEngine {
    nonisolated static func stalledConsumerRecoveryAllowed(consumerIsPaused: Bool, allowPausedConsumer: Bool) -> Bool {
        !consumerIsPaused || allowPausedConsumer
    }
}

// MARK: - OneShotSlot (AE#595, AE#1153) & RerouteVerdictMemory (#199)

struct OneShotSlot<Value> {
    private var value: Value? = nil, attempted = false
    var current: Value? { value }

    mutating func resolve(_ make: () -> Value?) -> Value? {
        if let value { return value }
        guard !attempted else { return nil }
        attempted = true; value = make(); return value
    }

    @discardableResult mutating func reset() -> Value? {
        let held = value; value = nil; attempted = false; return held
    }

    @discardableResult mutating func release() -> Value? { value != nil ? reset() : nil }
}

struct RerouteVerdictMemory {
    private let capacity: Int, ttl: TimeInterval
    private var recordedAt: [String: Date] = [:]

    init(capacity: Int = 32, ttl: TimeInterval = 6 * 60 * 60) { self.capacity = capacity; self.ttl = ttl }

    mutating func record(_ url: URL, now: Date) {
        recordedAt[url.absoluteString] = now
        while recordedAt.count > capacity {
            guard let oldest = recordedAt.min(by: { $0.value < $1.value }) else { break }
            recordedAt.removeValue(forKey: oldest.key)
        }
    }

    mutating func remembers(_ url: URL, now: Date) -> Bool {
        guard let stamp = recordedAt[url.absoluteString] else { return false }
        guard now.timeIntervalSince(stamp) <= ttl else { recordedAt.removeValue(forKey: url.absoluteString); return false }
        return true
    }
}
