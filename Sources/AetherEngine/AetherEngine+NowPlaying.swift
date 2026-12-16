import AVFoundation
import Combine
import Foundation
import MediaPlayer

enum NowPlayingRouteKind: Equatable {
    case softwareVideo, nativeVideo, audioAVPlayer, audioFFmpeg
    var isAudio: Bool { self == .audioAVPlayer || self == .audioFFmpeg }
}

enum NowPlayingPublisherPlan: Equatable {
    case none, sessionCommands, sharedCenter(commands: Bool)
    var usesSharedSurface: Bool { if case .sharedCenter = self { return true }; return false }
}

struct NowPlayingOptIns: Equatable {
    var software = false
    var videoSession = false
    var videoCommands = false
    var audio = false
}

extension AetherEngine: SharedNowPlayingClient {

    nonisolated static func nowPlayingPlan(
        for kind: NowPlayingRouteKind, hasSession: Bool, optIns: NowPlayingOptIns, role: SharedOutputRole
    ) -> NowPlayingPublisherPlan {
        guard role == .primary else { return .none }
        switch kind {
        case .softwareVideo: return optIns.software ? .sharedCenter(commands: true) : .none
        case .nativeVideo:
            guard optIns.videoSession else { return .none }
            return hasSession ? (optIns.videoCommands ? .sessionCommands : .none)
                              : .sharedCenter(commands: optIns.videoCommands)
        case .audioAVPlayer:
            guard optIns.audio else { return .none }
            return hasSession ? .sessionCommands : .sharedCenter(commands: true)
        case .audioFFmpeg:
            return optIns.audio ? .sharedCenter(commands: true) : .none
        }
    }

    var nowPlayingOptIns: NowPlayingOptIns {
        NowPlayingOptIns(software: ownsSoftwareNowPlaying, videoSession: ownsVideoNowPlayingSession,
                         videoCommands: ownsVideoNowPlayingCommands, audio: ownsAudioNowPlaying)
    }

    func startSoftwareNowPlaying() { startNowPlayingPublisher(.softwareVideo, sessionCenter: nil) }

    func startNowPlayingPublisher(_ kind: NowPlayingRouteKind, sessionCenter: MPRemoteCommandCenter?) {
        stopNowPlayingPublisher(clearCard: false)
        let plan = Self.nowPlayingPlan(for: kind, hasSession: sessionCenter != nil,
                                       optIns: nowPlayingOptIns, role: loadedOptions.sharedOutputRole)
        guard plan != .none else {
            dropRetainedNowPlayingCard(clear: true)
            nowPlayingArbiter.release(self)
            return
        }
        let controller = SoftwareNowPlayingController(sink: makeNowPlayingSink(plan, sessionCenter), transport: self)
        nowPlayingController = controller
        nowPlayingRoute = (kind, plan)
        controller.setTracks(nowPlayingTrackAvailability)

        Publishers.CombineLatest4($state, $isBuffering, $duration, $isLive)
            .sink { [weak self] _ in Task { @MainActor in self?.nowPlayingStateChanged() } }
            .store(in: &nowPlayingCancellables)
        clock.$currentTime
            .sink { [weak self] elapsed in self?.nowPlayingController?.clockTick(elapsed) }
            .store(in: &nowPlayingCancellables)
        #if os(tvOS)
        if plan.usesSharedSurface {
            Timer.publish(every: 2, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in self?.refreshSoftwareNowPlaying() }
                .store(in: &nowPlayingCancellables)
        }
        #endif

        if plan.usesSharedSurface {
            if nowPlayingArbiter.enlist(self) { activateNowPlayingController() }
            else { dropRetainedNowPlayingCard(clear: true) }
        } else {
            nowPlayingArbiter.release(self)
            dropRetainedNowPlayingCard(clear: true)
            activateNowPlayingController()
        }
    }

    private func activateNowPlayingController() {
        guard let controller = nowPlayingController, !controller.isActive else { return }
        controller.start(skipInterval: remoteSkipInterval)
        if nowPlayingRoute?.kind == .softwareVideo { softwareNowPlayingActive = true }
        refreshSoftwareNowPlaying()
        dropRetainedNowPlayingCard(clear: false)
        refreshNowPlayingIdentity()
    }

    func stopNowPlayingPublisher(clearCard: Bool = true) {
        if let controller = nowPlayingController {
            if !clearCard, controller.isActive, nowPlayingRoute?.plan.usesSharedSurface == true {
                retainedNowPlayingSink = controller.sink
            }
            controller.stop(clearCard: clearCard)
        }
        nowPlayingController = nil
        nowPlayingRoute = nil
        nowPlayingCancellables.removeAll()
        if softwareNowPlayingActive { softwareNowPlayingActive = false }
    }

    func stopSoftwareNowPlaying() { stopNowPlayingPublisher() }

    func finishNowPlaying() {
        stopNowPlayingPublisher(clearCard: true)
        dropRetainedNowPlayingCard(clear: true)
        nowPlayingArbiter.release(self)
    }

    private func dropRetainedNowPlayingCard(clear: Bool) {
        if clear { retainedNowPlayingSink?.clearCard() }
        retainedNowPlayingSink = nil
    }

    private func nowPlayingStateChanged() {
        if state == .playing, nowPlayingRoute?.plan.usesSharedSurface == true { nowPlayingArbiter.claim(self) }
        refreshSoftwareNowPlaying()
    }

    func sharedNowPlayingOwnershipChanged(isOwner: Bool) {
        guard let controller = nowPlayingController, nowPlayingRoute?.plan.usesSharedSurface == true else { return }
        if isOwner {
            activateNowPlayingController()
        } else {
            controller.stop(clearCard: true)
            if softwareNowPlayingActive { softwareNowPlayingActive = false }
        }
    }

    func refreshSoftwareNowPlaying() {
        nowPlayingController?.refresh(requestedRate: desiredRate, isBuffering: isBuffering)
    }

    func refreshNowPlayingIdentity() {
        guard let controller = nowPlayingController, let route = nowPlayingRoute, route.plan.usesSharedSurface else { return }
        let items = pendingExternalMetadata
        let explicit = route.kind.isAudio ? pendingAudioNowPlayingInfo : pendingVideoNowPlayingInfo
        let generation = loadGeneration
        let ticket = controller.beginIdentityUpdate()
        Task { @MainActor [weak self] in
            var identity = await SoftwareNowPlayingIdentity.make(from: items)
            identity.merge(explicit) { _, new in new }
            guard let self, self.loadGeneration == generation, self.nowPlayingController === controller else { return }
            controller.setIdentity(identity, ticket: ticket)
        }
    }

    var nowPlayingTrackAvailability: NowPlayingTrackAvailability {
        NowPlayingTrackAvailability(next: nowPlayingNextTrackHandler != nil, previous: nowPlayingPreviousTrackHandler != nil)
    }

    // MARK: SoftwareNowPlayingTransport

    func playFromRemote() {
        #if os(iOS) || os(tvOS)
        if rendererAudioSessionActivationEnabled || nativeAudioSessionActivationEnabled, state != .playing {
            do { try AVAudioSession.sharedInstance().setActive(true) }
            catch { EngineLog.emitLazy("[NowPlaying] audio session reactivation failed: \(error)", category: .engine) }
        }
        #endif
        play()
    }

    func togglePlayPauseFromRemote() {
        if state == .paused { playFromRemote() } else { togglePlayPause() }
    }

    func interceptRemoteCommand(_ command: NowPlayingRemoteCommand) -> Bool {
        nowPlayingCommandInterceptor?(command) ?? false
    }

    func seekFromRemoteCommand(to seconds: Double, departure: Double) async {
        guard seconds.isFinite else { return }
        await seek(to: seconds, origin: .remoteCommand, departure: departure)
    }

    func performTrackCommand(next: Bool) {
        (next ? nowPlayingNextTrackHandler : nowPlayingPreviousTrackHandler)?()
    }
}
