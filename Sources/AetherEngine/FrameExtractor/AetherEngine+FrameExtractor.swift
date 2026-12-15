import Foundation
import os

/// Thread-safe starvation inputs for extractor yield closures (MainActor writes, off-main reads).
final class ExtractorYieldState: @unchecked Sendable {
    private struct State: @unchecked Sendable { var active = false; weak var session: HLSVideoEngine?; var consecutiveHealthyTicks = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func activate(session: HLSVideoEngine) { state.withLockUnchecked { $0.active = true; $0.session = session; $0.consecutiveHealthyTicks = 0 } }
    func activatePipeline() { state.withLockUnchecked { $0.active = true; $0.session = nil; $0.consecutiveHealthyTicks = 0 } }
    func deactivate() { state.withLockUnchecked { $0.active = false; $0.session = nil; $0.consecutiveHealthyTicks = 0 } }
    func recordTick(healthy: Bool) { state.withLockUnchecked { $0.consecutiveHealthyTicks = healthy ? $0.consecutiveHealthyTicks + 1 : 0 } }
    func setForwardBuffer(_ seconds: Double?) { recordTick(healthy: (seconds ?? -1) >= FrameExtractor.yieldMinForwardBufferSeconds) }
    func recordSoftwareTick(_ healthy: Bool?) { if let healthy { recordTick(healthy: healthy) } }

    static let softwareMinimumReaderRunwayBytes = 4 * 1_048_576

    static func softwareTickVerdict(state: PlaybackState, isLive: Bool, isRebuffering: Bool,
                                    displayCushionSeconds: Double?, readerWindowAheadBytes: Int?) -> Bool? {
        guard !isRebuffering else { return false }
        switch state {
        case .paused: return true
        case .seeking, .loading: return nil
        case .playing: break
        default: return false
        }
        guard (displayCushionSeconds ?? 0) > 0 else { return false }
        return isLive || (readerWindowAheadBytes ?? Int.max) >= softwareMinimumReaderRunwayBytes
    }

    func snapshot() -> (active: Bool, session: HLSVideoEngine?, consecutiveHealthyTicks: Int) {
        state.withLockUnchecked { ($0.active, $0.session, $0.consecutiveHealthyTicks) }
    }

    func shouldYieldNow() -> Bool {
        let snap = snapshot()
        guard snap.active else { return false }
        return FrameExtractor.shouldYield(restartInFlight: snap.session?.restartInFlight ?? false,
                                          consecutiveHealthyTicks: snap.consecutiveHealthyTicks)
    }
}

extension AetherEngine {
    /// Session-coupled `FrameExtractor` for the loaded source (URL or clonable custom reader),
    /// pinned to the active disc title (AE#105, AE#1170) and live headers (AE#792).
    public func makeFrameExtractor() -> FrameExtractor? {
        if isCustomSource {
            guard let clone = customReader?.makeIndependentReader() else { return nil }
            return FrameExtractor(reader: clone, formatHint: customFormatHint, selectTitleID: activeDiscTitleID,
                                  decryption: loadedOptions.decryption, yieldWhile: sessionYieldSignal())
        }
        guard let url = loadedURL else { return nil }
        return FrameExtractor(url: url, requestHeaderStore: sessionRequestHeaders, selectTitleID: activeDiscTitleID,
                              decryption: loadedOptions.decryption, yieldWhile: sessionYieldSignal())
    }

    /// Session-coupled extractor over a host-chosen URL whose traffic defers to a starved pipeline.
    public func makeFrameExtractor(url: URL, httpHeaders: [String: String] = [:]) -> FrameExtractor {
        FrameExtractor(url: url, httpHeaders: httpHeaders, yieldWhile: sessionYieldSignal())
    }

    private func sessionYieldSignal() -> (@Sendable () -> Bool) {
        let state = extractorYieldState
        return { state.shouldYieldNow() }
    }
}
