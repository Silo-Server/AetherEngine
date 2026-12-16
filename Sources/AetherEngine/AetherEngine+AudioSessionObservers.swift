import AVFoundation
import Foundation

/// Pure: channel count a renderer path asks the audio session for (F4).
nonisolated func preferredOutputChannels(sourceChannels: Int?, maxOutput: Int) -> Int {
    min(sourceChannels ?? maxOutput, maxOutput)
}

/// Consolidated AVAudioSession observers and interruption/route-change guards for renderer paths (F3, F4, F5).
extension AetherEngine {

    // MARK: - Channel count follow (F4)

    nonisolated static func channelPreferenceTarget(
        preferredNow: Int, sourceChannels: Int?, maxOutput: Int,
        route: String = "", landed: LandedChannelPreference? = nil
    ) -> Int? {
        let wanted = preferredOutputChannels(sourceChannels: sourceChannels, maxOutput: maxOutput)
        if wanted == preferredNow { return nil }
        if let landed, landed.wanted == wanted, landed.maxOutput == maxOutput, landed.route == route,
           landed.landed == preferredNow {
            return nil
        }
        return wanted
    }

    var ownsChannelPreference: Bool {
        rendererAudioSessionActivationEnabled && (softwareHost != nil || audioHost != nil)
    }

    #if os(iOS) || os(tvOS)
    func installChannelCountChangeObserver() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshRendererChannelPreference(reason: "route change") }
        }
        retainLifecycleObserver(observer)
    }

    func refreshRendererChannelPreference(reason: String) {
        guard ownsChannelPreference else { return }
        holdRendererChannelPreference()
        let sources = SharedOutputCoordinator.shared.preferredSourceChannels ?? ownSourceChannels()
        _ = enqueueAudioSessionTransition {
            let session = AVAudioSession.sharedInstance()
            guard session.maximumOutputNumberOfChannels > 0,
                  let wanted = AetherEngine.channelPreferenceTarget(
                      preferredNow: session.preferredOutputNumberOfChannels,
                      sourceChannels: sources, maxOutput: session.maximumOutputNumberOfChannels,
                      route: AetherEngine.channelPreferenceRouteIdentity(session),
                      landed: ChannelPreferenceLedger.shared.landed
                  ) else { return }
            guard let landed = AetherEngine.writeRendererChannelPreference(
                wanted: wanted, maxOutput: session.maximumOutputNumberOfChannels, reason: reason) else { return }
            EngineLog.emitLazy("[AetherEngine] \(reason): channel preference -> \(landed) (wanted=\(wanted) source=\(sources?.formatted() ?? "unknown") max=\(session.maximumOutputNumberOfChannels) output=\(session.outputNumberOfChannels))", category: .engine)
        }
    }
    #endif

    // MARK: - Route removal auto-pause (F3)

    nonisolated static let routeChangeReasonOldDeviceUnavailableRaw: UInt = 2

    /// Outputs whose removal pauses renderer paths (HDMI excluded intentionally).
    nonisolated static let routeRemovalPausingPortTypes: Set<String> = [
        "Headphones", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "AirPlay", "USBAudio",
    ]

    nonisolated static func routeRemovalShouldPause(reasonRaw: UInt?, previousOutputPortTypes: [String]) -> Bool {
        reasonRaw == routeChangeReasonOldDeviceUnavailableRaw
            && previousOutputPortTypes.contains(where: routeRemovalPausingPortTypes.contains)
    }

    func noteOutputRouteRemoved() {
        resumeAfterInterruption = false
        playDeferredByInterruption = false
        guard softwareHost != nil || audioHost != nil else { return }
        guard state == .playing || state == .seeking else { return }
        EngineLog.emitLazy("[AetherEngine] audio route removed while playing; pausing like AVPlayer", category: .engine)
        pause()
    }

    #if os(iOS) || os(tvOS)
    func installRouteRemovalObserver() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo ?? [:]
            let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let portTypes = previous?.outputs.map(\.portType.rawValue) ?? []
            guard Self.routeRemovalShouldPause(reasonRaw: reasonRaw, previousOutputPortTypes: portTypes) else { return }
            Task { @MainActor in self?.noteOutputRouteRemoved() }
        }
        retainLifecycleObserver(observer)
    }
    #endif

    // MARK: - Audio interruption transport guard (F5)

    nonisolated static func interruptionHoldsTransport(interrupted: Bool, rendererPath: Bool) -> Bool {
        interrupted && rendererPath
    }

    func deferPlayForInterruption() -> Bool {
        guard Self.interruptionHoldsTransport(
            interrupted: audioInterruptionActive, rendererPath: softwareHost != nil || audioHost != nil
        ) else { return false }
        if playDeferredByInterruption {
            audioInterruptionActive = false
            playDeferredByInterruption = false
            EngineLog.emitLazy("[AetherEngine] play() pressed again during an interruption: reactivating the session, then playing", category: .engine)
            playAfterReactivatingSession()
            return true
        }
        playDeferredByInterruption = true
        EngineLog.emitLazy("[AetherEngine] play() held: an audio interruption is active; it runs when the interruption ends", category: .engine)
        return true
    }

    func playAfterReactivatingSession() {
        let pausesBefore = userPauseCount, loadBefore = loadGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.activateRendererAudioSession()
            if self.nativeHost != nil, !self.rendererAudioSessionActivationEnabled {
                await self.activateNativeAudioSession("play pressed again during an interruption")
            }
            guard self.userPauseCount == pausesBefore, self.loadGeneration == loadBefore else { return }
            self.play()
        }
    }

    nonisolated static func interruptionEndShouldPlay(
        armed: Bool, shouldResume: Bool, deferredPlay: Bool, backgroundSafe: Bool
    ) -> Bool {
        ((armed && shouldResume) || deferredPlay) && backgroundSafe
    }

    func noteAudioInterruptionBegan() { audioInterruptionActive = true }

    func noteAudioInterruptionEnded() -> Bool {
        audioInterruptionActive = false
        let deferred = playDeferredByInterruption
        playDeferredByInterruption = false
        return deferred
    }
}
